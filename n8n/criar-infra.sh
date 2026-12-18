#!/usr/bin/env bash
# Provisiona o n8n na AWS (ECS + EC2 + ALB + RDS) via AWS CLI, em dois modos:
#   single -> 1 container n8n (plano: n8n-ha-single-mode.md)
#   queue  -> main + 2 workers + ElastiCache Valkey (plano: n8n-queue-mode.md)
# Uso:   ./criar-infra.sh <etapa|comando> [modo]
#        ./criar-infra.sh ligar single|queue      (modo obrigatório; troca de modo para o outro automaticamente)
#        ./criar-infra.sh desligar                (sem modo: desliga TUDO que estiver ligado, de single ou de queue)
# Só um modo roda por vez (mesma EC2, mesmo ASG, mesmo RDS e mesmo domínio).
# O RDS `n8n` é sempre o mesmo e já existente: o script só o liga/desliga, nunca cria outro (etapa 4 é de uso único).
# Segredos vêm do n8n/.env (nunca versionado). IDs não secretos ficam em n8n/.state.
set -euo pipefail
cd "$(dirname "$0")"

# Lê o .env de forma LITERAL (sem `source`): valores com `$`, aspas ou espaços não são expandidos pelo shell
# (um `$5` numa senha derrubava o script com `set -u`).
while IFS= read -r _line || [ -n "$_line" ]; do
  case "$_line" in ''|'#'*) continue ;; esac
  _k=${_line%%=*}; _v=${_line#*=}
  case "$_k" in [A-Za-z_]*) export "$_k=$_v" ;; esac
done < .env
unset _line _k _v
export AWS_PROFILE AWS_REGION AWS_DEFAULT_REGION="$AWS_REGION"

STATE=.state
touch "$STATE"
save() { grep -v "^$1=" "$STATE" > "$STATE.tmp" || true; echo "$1=$2" >> "$STATE.tmp"; mv "$STATE.tmp" "$STATE"; }
load() { set +u; source "$STATE"; set -u; }

# Define as variáveis do modo escolhido (single ou queue). OUTRO = o modo que precisa estar parado.
modo_set() {
  case "${1:-}" in
    single) MODO=single; OUTRO=queue
            SVC_MAIN=service-n8n;      SVC_WORKER=""
            TG_NAME=tg-n8n;            TG_KEY=TG_ARN;      INSTANCE_TYPE=t3.micro ;;
    queue)  MODO=queue;  OUTRO=single
            SVC_MAIN=service-n8n-main; SVC_WORKER=service-n8n-worker
            TG_NAME=tg-n8n-main;       TG_KEY=TG_MAIN_ARN; INSTANCE_TYPE=t3.small ;;
    *) echo "Informe o modo: single ou queue"; exit 1 ;;
  esac
}
# desiredCount de um service (0 se não existir ou estiver INACTIVE)
svc_desired() {
  local d; d=$(aws ecs describe-services --cluster cluster-n8n --services "$1" \
    --query 'services[?status==`ACTIVE`]|[0].desiredCount' --output text 2>/dev/null || true)
  case "$d" in ''|None) echo 0 ;; *) echo "$d" ;; esac
}
# Modo ativo gravado no .state pelo `ligar` (single se ainda não houver)
modo_ativo() { load; echo "${MODO_ATIVO:-single}"; }

etapa_1() {
  echo ">> Etapa 1: descobertas (somente leitura)"
  save VPC_ID "$(aws ec2 describe-vpcs --filters Name=isDefault,Values=true --query 'Vpcs[0].VpcId' --output text)"
  load
  save SUBNET_A "$(aws ec2 describe-subnets --filters Name=vpc-id,Values="$VPC_ID" Name=availability-zone,Values="${AWS_REGION}a" --query 'Subnets[0].SubnetId' --output text)"
  save SUBNET_B "$(aws ec2 describe-subnets --filters Name=vpc-id,Values="$VPC_ID" Name=availability-zone,Values="${AWS_REGION}b" --query 'Subnets[0].SubnetId' --output text)"
  save ZONE_ID "$(aws route53 list-hosted-zones-by-name --dns-name bcv.dev.br --max-items 1 --query 'HostedZones[0].Id' --output text | sed 's#/hostedzone/##')"
  save AMI_ID "$(aws ssm get-parameter --name /aws/service/ecs/optimized-ami/amazon-linux-2023/recommended/image_id --query Parameter.Value --output text)"
  load; cat "$STATE"
}

etapa_2() {
  echo ">> Etapa 2: certificado ACM wildcard *.bcv.dev.br"
  load
  if [ -z "${CERT_ARN:-}" ]; then
    CERT_ARN=$(aws acm request-certificate --domain-name '*.bcv.dev.br' --validation-method DNS \
      --tags Key=Name,Value=wildcard-bcv-dev-br --query CertificateArn --output text)
    save CERT_ARN "$CERT_ARN"
  fi
  echo "CERT_ARN=$CERT_ARN"
  local rec=""
  for _ in $(seq 1 24); do
    rec=$(aws acm describe-certificate --certificate-arn "$CERT_ARN" \
      --query 'Certificate.DomainValidationOptions[0].ResourceRecord.[Name,Value]' --output text)
    [ "$rec" != "None" ] && [ -n "$rec" ] && break
    sleep 5
  done
  local name value batch
  name=$(printf '%s' "$rec" | cut -f1); value=$(printf '%s' "$rec" | cut -f2)
  batch=$(mktemp)
  cat > "$batch" <<EOF
{"Comment":"validacao ACM n8n","Changes":[{"Action":"UPSERT","ResourceRecordSet":{"Name":"$name","Type":"CNAME","TTL":300,"ResourceRecords":[{"Value":"$value"}]}}]}
EOF
  aws route53 change-resource-record-sets --hosted-zone-id "$ZONE_ID" --change-batch "file://$batch" \
    --query 'ChangeInfo.Status' --output text
  rm -f "$batch"
  echo "Aguardando validação do certificado..."
  aws acm wait certificate-validated --certificate-arn "$CERT_ARN"
  aws acm describe-certificate --certificate-arn "$CERT_ARN" --query 'Certificate.[DomainName,Status]' --output text
}

# Cria o SG se não existir e devolve o ID. Obs.: descrições do EC2 não aceitam acentos.
sg_get_or_create() {
  local name=$1 desc=$2 id
  id=$(aws ec2 describe-security-groups --filters Name=group-name,Values="$name" Name=vpc-id,Values="$VPC_ID" \
    --query 'SecurityGroups[0].GroupId' --output text)
  if [ "$id" = "None" ]; then
    id=$(aws ec2 create-security-group --group-name "$name" --description "$desc" --vpc-id "$VPC_ID" \
      --tag-specifications "ResourceType=security-group,Tags=[{Key=Name,Value=$name}]" \
      --query GroupId --output text)
  fi
  echo "$id"
}

etapa_3() {
  echo ">> Etapa 3: security groups n8n-alb, n8n-ec2, n8n-db"
  load
  SG_ALB=$(sg_get_or_create n8n-alb "SG do ALB do n8n");  save SG_ALB "$SG_ALB"
  SG_EC2=$(sg_get_or_create n8n-ec2 "SG da EC2 do n8n");  save SG_EC2 "$SG_EC2"
  SG_DB=$(sg_get_or_create  n8n-db  "SG do RDS do n8n");  save SG_DB  "$SG_DB"

  # inbound (ignora erro de regra duplicada para ser reexecutável)
  aws ec2 authorize-security-group-ingress --group-id "$SG_ALB" --ip-permissions \
    'IpProtocol=tcp,FromPort=443,ToPort=443,IpRanges=[{CidrIp=0.0.0.0/0,Description="acesso publico HTTPS"}]' \
    >/dev/null 2>&1 || echo "(regra n8n-alb 443 já existe)"
  aws ec2 authorize-security-group-ingress --group-id "$SG_EC2" --ip-permissions \
    "IpProtocol=tcp,FromPort=0,ToPort=65535,UserIdGroupPairs=[{GroupId=$SG_ALB,Description=\"acesso vindo de n8n-alb\"}]" \
    >/dev/null 2>&1 || echo "(regra n8n-ec2 já existe)"
  aws ec2 authorize-security-group-ingress --group-id "$SG_DB" --ip-permissions \
    "IpProtocol=tcp,FromPort=5432,ToPort=5432,UserIdGroupPairs=[{GroupId=$SG_EC2,Description=\"acesso vindo de n8n-ec2\"}]" \
    >/dev/null 2>&1 || echo "(regra n8n-db já existe)"

  aws ec2 describe-security-groups --group-ids "$SG_ALB" "$SG_EC2" "$SG_DB" \
    --query 'SecurityGroups[].[GroupName,GroupId,IpPermissions[].[FromPort,ToPort,IpRanges[0].CidrIp,UserIdGroupPairs[0].GroupId,(IpRanges[0].Description||UserIdGroupPairs[0].Description)]]' \
    --output json
}

etapa_4() {
  echo ">> Etapa 4: RDS PostgreSQL 'n8n' (db.t3.micro, 20 GB, sem backup, single-AZ)"
  load
  if ! aws rds describe-db-subnet-groups --db-subnet-group-name n8n >/dev/null 2>&1; then
    aws rds create-db-subnet-group --db-subnet-group-name n8n \
      --db-subnet-group-description "subnets 2a e 2b do n8n" \
      --subnet-ids "$SUBNET_A" "$SUBNET_B" --query 'DBSubnetGroup.DBSubnetGroupName' --output text
  fi
  if ! aws rds describe-db-instances --db-instance-identifier n8n >/dev/null 2>&1; then
    # usuário/senha vão por arquivo temporário (600), não por argumento de linha de comando
    local req; req=$(mktemp); chmod 600 "$req"
    cat > "$req" <<EOF
{
  "DBInstanceIdentifier": "n8n",
  "DBInstanceClass": "db.t3.micro",
  "Engine": "postgres",
  "EngineVersion": "18.6",
  "AllocatedStorage": 20,
  "BackupRetentionPeriod": 0,
  "MasterUsername": "$DB_POSTGRESDB_USER",
  "MasterUserPassword": "$DB_POSTGRESDB_PASSWORD",
  "DBName": "n8n",
  "VpcSecurityGroupIds": ["$SG_DB"],
  "DBSubnetGroupName": "n8n",
  "MultiAZ": false,
  "PubliclyAccessible": false,
  "Tags": [{"Key": "Name", "Value": "n8n"}]
}
EOF
    aws rds create-db-instance --cli-input-json "file://$req" \
      --query 'DBInstance.[DBInstanceIdentifier,DBInstanceStatus,EngineVersion]' --output text
    rm -f "$req"
  else
    echo "(RDS n8n já existe)"
  fi
  echo "Aguardando o RDS ficar disponível..."
  aws rds wait db-instance-available --db-instance-identifier n8n
  save RDS_ENDPOINT "$(aws rds describe-db-instances --db-instance-identifier n8n --query 'DBInstances[0].Endpoint.Address' --output text)"
  aws rds describe-db-instances --db-instance-identifier n8n \
    --query 'DBInstances[0].[DBInstanceStatus,EngineVersion,AllocatedStorage,BackupRetentionPeriod,MultiAZ,PubliclyAccessible,StorageType]' --output text
  load; echo "RDS_ENDPOINT=$RDS_ENDPOINT"
}

etapa_5() {
  echo ">> Etapa 5: cluster cluster-n8n e log group /ecs/task-def-n8n (sem custo)"
  aws ecs create-cluster --cluster-name cluster-n8n --tags key=Name,value=cluster-n8n \
    --query 'cluster.[clusterName,status]' --output text
  aws logs create-log-group --log-group-name /ecs/task-def-n8n 2>/dev/null || echo "(log group já existe)"
  aws logs put-retention-policy --log-group-name /ecs/task-def-n8n --retention-in-days 7
  echo "ok"
}

# Devolve o número da versão do lt-n8n com o tipo de instância pedido (cria a versão se não existir,
# copiando a versão 1 e trocando só o InstanceType). single=t3.micro, queue=t3.small.
lt_ensure_version() {
  local it=$1 v
  v=$(aws ec2 describe-launch-template-versions --launch-template-name lt-n8n \
    --query "LaunchTemplateVersions[?LaunchTemplateData.InstanceType=='$it'].VersionNumber | [-1]" --output text)
  if [ -z "$v" ] || [ "$v" = "None" ]; then
    v=$(aws ec2 create-launch-template-version --launch-template-name lt-n8n --source-version 1 \
      --version-description "InstanceType $it" --launch-template-data "{\"InstanceType\":\"$it\"}" \
      --query 'LaunchTemplateVersion.VersionNumber' --output text)
  fi
  echo "$v"
}

# Garante que o ASG use o launch template do tipo de instância do modo. Se a EC2 atual for de outro tipo,
# zera o ASG e espera terminar (os services do outro modo já devem estar parados).
asg_aplicar_tipo() {
  local it=$1 v iid atual
  v=$(lt_ensure_version "$it")
  iid=$(aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names asg-n8n \
    --query 'AutoScalingGroups[0].Instances[0].InstanceId' --output text)
  if [ "$iid" != "None" ]; then
    atual=$(aws ec2 describe-instances --instance-ids "$iid" --query 'Reservations[0].Instances[0].InstanceType' --output text)
    if [ "$atual" != "$it" ]; then
      echo "EC2 atual é $atual e o modo pede $it: terminando a instância para o ASG recriar"
      aws autoscaling update-auto-scaling-group --auto-scaling-group-name asg-n8n --min-size 0 --desired-capacity 0
      for _ in $(seq 1 60); do
        [ "$(aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names asg-n8n --query 'length(AutoScalingGroups[0].Instances)' --output text)" = "0" ] && break; sleep 10
      done
    fi
  fi
  aws autoscaling update-auto-scaling-group --auto-scaling-group-name asg-n8n \
    --launch-template "LaunchTemplateName=lt-n8n,Version=$v"
  echo "asg-n8n usa lt-n8n versão $v ($it)"
}

etapa_5b() {
  echo ">> Etapa 5b: launch template lt-n8n + Auto Scaling group asg-n8n (sem capacity provider) -- GERA CUSTO"
  load
  local ud lt
  ud=$(printf '#!/bin/bash\necho ECS_CLUSTER=cluster-n8n >> /etc/ecs/ecs.config\n' | base64 -w0)

  # Launch template: AMI ECS-optimized AL2023 resolvida via SSM (sempre a mais recente recomendada),
  # IMDSv2 obrigatório, disco gp3, IP público (VPC default, sem NAT) e SG n8n-ec2.
  # Versão 1 = t3.micro (modo single); a versão do modo queue (t3.small) é criada por lt_ensure_version.
  if ! aws ec2 describe-launch-templates --launch-template-names lt-n8n >/dev/null 2>&1; then
    lt=$(mktemp)
    cat > "$lt" <<EOF
{
  "ImageId": "resolve:ssm:/aws/service/ecs/optimized-ami/amazon-linux-2023/recommended/image_id",
  "InstanceType": "t3.micro",
  "IamInstanceProfile": { "Name": "ecsInstanceRole" },
  "UserData": "$ud",
  "NetworkInterfaces": [
    { "DeviceIndex": 0, "AssociatePublicIpAddress": true, "Groups": ["$SG_EC2"], "DeleteOnTermination": true }
  ],
  "MetadataOptions": { "HttpTokens": "required", "HttpEndpoint": "enabled", "HttpPutResponseHopLimit": 2 },
  "BlockDeviceMappings": [
    { "DeviceName": "/dev/xvda", "Ebs": { "VolumeType": "gp3", "VolumeSize": 30, "Encrypted": true, "DeleteOnTermination": true } }
  ],
  "TagSpecifications": [
    { "ResourceType": "instance", "Tags": [{ "Key": "Name", "Value": "n8n-ec2" }] },
    { "ResourceType": "volume",   "Tags": [{ "Key": "Name", "Value": "n8n-ec2" }] }
  ]
}
EOF
    aws ec2 create-launch-template --launch-template-name lt-n8n \
      --version-description "ECS-optimized AL2023 t3.micro IMDSv2" --launch-template-data "file://$lt" \
      --tag-specifications 'ResourceType=launch-template,Tags=[{Key=Name,Value=lt-n8n}]' \
      --query 'LaunchTemplate.[LaunchTemplateName,LatestVersionNumber]' --output text
    rm -f "$lt"
  else
    echo "(launch template lt-n8n já existe)"
  fi

  # Auto Scaling group: 1 instância (min=desired=max=1) em 2 AZs; o ASG a substitui se ficar não saudável.
  # Versão explícita do launch template (não $Latest): o `ligar` troca a versão conforme o modo.
  if [ "$(aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names asg-n8n --query 'length(AutoScalingGroups)' --output text)" = "0" ]; then
    aws autoscaling create-auto-scaling-group --auto-scaling-group-name asg-n8n \
      --launch-template "LaunchTemplateName=lt-n8n,Version=$(lt_ensure_version t3.micro)" \
      --min-size 1 --max-size 1 --desired-capacity 1 \
      --vpc-zone-identifier "$SUBNET_A,$SUBNET_B" \
      --health-check-type EC2 --health-check-grace-period 120 \
      --tags Key=Name,Value=n8n-ec2,PropagateAtLaunch=true
    echo "asg-n8n criado"
  else
    echo "(asg-n8n já existe)"
  fi

  # Sem capacity provider (decisão): a instância entra no cluster pelo ECS_CLUSTER do user data
  # e o service usa launch type EC2.

  echo "Aguardando a instância do ASG registrar no cluster..."
  local iid ci=""
  for _ in $(seq 1 40); do
    iid=$(aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names asg-n8n --query 'AutoScalingGroups[0].Instances[0].InstanceId' --output text)
    if [ "$iid" != "None" ]; then
      ci=$(aws ecs list-container-instances --cluster cluster-n8n --filter "ec2InstanceId == $iid" --query 'containerInstanceArns[0]' --output text)
      [ "$ci" != "None" ] && break
    fi
    sleep 10
  done
  [ "$ci" != "None" ] && [ -n "$ci" ] || { echo "instância do ASG não registrou no cluster a tempo"; return 1; }
  aws ec2 describe-instances --instance-ids "$iid" \
    --query 'Reservations[0].Instances[0].[InstanceId,InstanceType,State.Name,Placement.AvailabilityZone,PublicIpAddress,ImageId]' --output text
  aws ecs describe-container-instances --cluster cluster-n8n --container-instances "$ci" \
    --query 'containerInstances[0].[status,agentConnected,remainingResources[?name==`MEMORY`].integerValue|[0]]' --output text
}

# Segredos no SSM Parameter Store (SecureString, chave padrão aws/ssm): DB_POSTGRESDB_PASSWORD e N8N_ENCRYPTION_KEY
# ficam em /n8n/<NOME> e as task defs só referenciam o ARN (`secrets`), nunca o valor. O ECS os injeta na
# subida do container usando o task execution role (ecsTaskExecutionRole), que precisa de ssm:GetParameters
# em /n8n/* (política em n8n/iam/). Os valores vêm do .env deste script e nunca são impressos.
#   etapa_ssm            -> publica só o que ainda não existe no SSM (precisa só de leitura se já existir)
#   etapa_ssm forcar     -> sobrescreve com o valor atual do .env (rotação; precisa de ssm:PutParameter)
# Obs.: o valor é lido pelo container apenas na subida: depois de rotacionar, faça novo deploy (reaplicar).
etapa_ssm() {
  local modo=${1:-} nome valor req v
  echo ">> SSM Parameter Store: /n8n/DB_POSTGRESDB_PASSWORD e /n8n/N8N_ENCRYPTION_KEY"
  save ACCOUNT_ID "$(aws sts get-caller-identity --query Account --output text)"
  load
  # task execution role: precisa existir (o usuário n8n não consegue criá-lo nem inspecioná-lo, só listá-lo)
  if [ -z "$(aws iam list-roles --query "Roles[?RoleName=='ecsTaskExecutionRole'].Arn" --output text)" ]; then
    echo "ERRO: role ecsTaskExecutionRole não existe. Crie-o (ver n8n/iam/README) e rode de novo."; exit 1
  fi
  save TASK_EXEC_ROLE_ARN "arn:aws:iam::${ACCOUNT_ID}:role/ecsTaskExecutionRole"
  load
  for nome in DB_POSTGRESDB_PASSWORD N8N_ENCRYPTION_KEY; do
    if [ "$modo" != forcar ] && aws ssm get-parameter --name "/n8n/$nome" --query 'Parameter.Version' --output text >/dev/null 2>&1; then
      echo "(/n8n/$nome já existe no SSM; use '$0 ssm-secrets forcar' para sobrescrever)"
      continue
    fi
    valor=${!nome:-}
    [ -n "$valor" ] || { echo "ERRO: $nome vazio no .env"; exit 1; }
    # valor vai por arquivo temporário 600 (não por argumento de linha de comando)
    req=$(mktemp); chmod 600 "$req"
    VALOR="$valor" NOME="/n8n/$nome" python3 -I -c 'import os,json; print(json.dumps({"Name":os.environ["NOME"],"Value":os.environ["VALOR"],"Type":"SecureString","Overwrite":True,"Description":"n8n: segredo injetado nas task definitions","Tier":"Standard"}))' > "$req"
    v=$(aws ssm put-parameter --cli-input-json "file://$req" --query Version --output text) || { rm -f "$req"; echo "ERRO ao gravar /n8n/$nome (falta ssm:PutParameter?)"; exit 1; }
    rm -f "$req"
    echo "/n8n/$nome gravado (versão $v)"
  done
}

# Remove (deregister + delete) as revisões antigas da família que ainda guardam segredo em texto claro.
# Só roda depois de o service já usar a revisão nova.
taskdef_limpar_antigas() {
  local fam=$1 ultima rev
  # revisão mais nova ACTIVE da família EXATA (family-prefix também casaria task-def-n8n-main/-worker)
  ultima=$(aws ecs describe-task-definition --task-definition "$fam" --query 'taskDefinition.taskDefinitionArn' --output text 2>/dev/null || true)
  [ -n "$ultima" ] && [ "$ultima" != "None" ] || return 0
  for rev in $(aws ecs list-task-definitions --family-prefix "$fam" --status ACTIVE --query 'taskDefinitionArns[]' --output text); do
    [ "$rev" = "$ultima" ] && continue
    case "${rev##*/}" in "$fam":*) ;; *) continue ;; esac
    aws ecs deregister-task-definition --task-definition "${rev##*/}" --query 'taskDefinition.[family,revision,status]' --output text
    aws ecs delete-task-definitions --task-definitions "${rev##*/}" --query 'taskDefinitions[0].[family,revision,status]' --output text || true
  done
}

# Renderiza um template com envsubst (só as variáveis listadas) e registra a task definition.
# O arquivo renderizado NÃO contém mais segredos (só ARNs do SSM), mas continua em temporário 600 e é apagado.
registrar_taskdef() {
  local template=$1 out
  command -v envsubst >/dev/null || { echo "envsubst não encontrado"; exit 1; }
  [ -n "${ACCOUNT_ID:-}" ] && [ -n "${TASK_EXEC_ROLE_ARN:-}" ] || { echo "ACCOUNT_ID/TASK_EXEC_ROLE_ARN vazios: rode a etapa ssm-secrets antes"; exit 1; }
  export RDS_ENDPOINT REDIS_ENDPOINT="${REDIS_ENDPOINT:-}" ACCOUNT_ID TASK_EXEC_ROLE_ARN
  out=$(mktemp); chmod 600 "$out"
  envsubst '${N8N_IMAGE} ${RDS_ENDPOINT} ${REDIS_ENDPOINT} ${DB_POSTGRESDB_USER} ${DOMAIN} ${ACCOUNT_ID} ${TASK_EXEC_ROLE_ARN}' \
    < "$template" > "$out"
  if grep -q '\${' "$out"; then echo "ERRO: placeholder não substituído em $template"; rm -f "$out"; exit 1; fi
  aws ecs register-task-definition --cli-input-json "file://$out" \
    --query 'taskDefinition.[family,revision,status]' --output text
  rm -f "$out"
}

etapa_6() {
  modo_set "${1:-single}"
  load
  if [ "$MODO" = single ]; then
    echo ">> Etapa 6 (single): task definition task-def-n8n (memoryReservation 650, sem memory/cpu de task)"
    registrar_taskdef task-def-n8n.json
    echo "-- conferência (task: cpu/memory devem ser None; container: memory None, memoryReservation 650)"
    aws ecs describe-task-definition --task-definition task-def-n8n \
      --query 'taskDefinition.[cpu,memory,containerDefinitions[0].memory,containerDefinitions[0].memoryReservation,containerDefinitions[0].image,networkMode]' --output text
  else
    echo ">> Etapa 6 (queue): task-def-n8n-main e task-def-n8n-worker (memoryReservation 512 cada, sem memory/cpu de task)"
    [ -n "${REDIS_ENDPOINT:-}" ] || { echo "REDIS_ENDPOINT vazio: rode a etapa q1-cache antes"; exit 1; }
    registrar_taskdef task-def-n8n-main.json
    registrar_taskdef task-def-n8n-worker.json
    echo "-- conferência (task: cpu/memory None; container: memory None, memoryReservation 512)"
    local f
    for f in task-def-n8n-main task-def-n8n-worker; do
      aws ecs describe-task-definition --task-definition "$f" \
        --query 'taskDefinition.[family,cpu,memory,containerDefinitions[0].memory,containerDefinitions[0].memoryReservation,networkMode]' --output text
    done
  fi
}

# Valkey (ElastiCache) do queue mode: SG n8n-cache, subnet group, parameter group (noeviction) e replication group.
# 1 nó cache.t4g.micro, sem réplica/failover/snapshot, com criptografia em trânsito (TLS) e sem senha AUTH
# (acesso restrito pelo SG). O n8n precisa de QUEUE_BULL_REDIS_TLS=true nas task defs. GERA CUSTO por hora.
etapa_q1() {
  echo ">> Etapa q1: Valkey n8n-cache (cache.t4g.micro, 1 nó, TLS, sem snapshot) -- GERA CUSTO"
  load
  SG_CACHE=$(sg_get_or_create n8n-cache "SG do Valkey do n8n"); save SG_CACHE "$SG_CACHE"
  aws ec2 authorize-security-group-ingress --group-id "$SG_CACHE" --ip-permissions \
    "IpProtocol=tcp,FromPort=6379,ToPort=6379,UserIdGroupPairs=[{GroupId=$SG_EC2,Description=\"acesso vindo de n8n-ec2\"}]" \
    >/dev/null 2>&1 || echo "(regra n8n-cache 6379 já existe)"
  if ! aws elasticache describe-cache-subnet-groups --cache-subnet-group-name n8n-cache >/dev/null 2>&1; then
    aws elasticache create-cache-subnet-group --cache-subnet-group-name n8n-cache \
      --cache-subnet-group-description "subnets 2a e 2b do n8n-cache" --subnet-ids "$SUBNET_A" "$SUBNET_B" \
      --query 'CacheSubnetGroup.CacheSubnetGroupName' --output text
  fi
  # BullMQ exige maxmemory-policy=noeviction (o padrão do ElastiCache é volatile-lru)
  if ! aws elasticache describe-cache-parameter-groups --cache-parameter-group-name n8n-cache >/dev/null 2>&1; then
    aws elasticache create-cache-parameter-group --cache-parameter-group-name n8n-cache \
      --cache-parameter-group-family valkey8 --description "n8n queue mode: noeviction" \
      --query 'CacheParameterGroup.CacheParameterGroupName' --output text
  fi
  aws elasticache modify-cache-parameter-group --cache-parameter-group-name n8n-cache \
    --parameter-name-values ParameterName=maxmemory-policy,ParameterValue=noeviction >/dev/null
  if ! aws elasticache describe-replication-groups --replication-group-id n8n-cache >/dev/null 2>&1; then
    aws elasticache create-replication-group --replication-group-id n8n-cache \
      --replication-group-description "n8n queue mode (Valkey)" \
      --engine valkey --engine-version 8.2 --cache-node-type cache.t4g.micro \
      --num-cache-clusters 1 --no-automatic-failover-enabled --no-multi-az-enabled \
      --snapshot-retention-limit 0 --transit-encryption-enabled \
      --cache-subnet-group-name n8n-cache --security-group-ids "$SG_CACHE" \
      --cache-parameter-group-name n8n-cache --tags Key=Name,Value=n8n-cache \
      --query 'ReplicationGroup.[ReplicationGroupId,Status]' --output text
  else
    echo "(replication group n8n-cache já existe)"
  fi
  echo "Aguardando o Valkey ficar disponível..."
  aws elasticache wait replication-group-available --replication-group-id n8n-cache
  save REDIS_ENDPOINT "$(aws elasticache describe-replication-groups --replication-group-id n8n-cache \
    --query 'ReplicationGroups[0].NodeGroups[0].PrimaryEndpoint.Address' --output text)"
  load; echo "REDIS_ENDPOINT=$REDIS_ENDPOINT"
  echo "-- conferência: criptografia em trânsito (deve ser True; modo required)"
  aws elasticache describe-replication-groups --replication-group-id n8n-cache \
    --query 'ReplicationGroups[0].[TransitEncryptionEnabled,TransitEncryptionMode,AtRestEncryptionEnabled,AuthTokenEnabled,Engine,CacheNodeType]' --output text
}

# Apaga o Valkey (não pode ser parado), se existir, em qualquer estado. Sem snapshot final. Remove só o
# replication group: SG, subnet group e parameter group são gratuitos e ficam para o próximo `ligar queue`.
valkey_apagar() {
  local st
  st=$(aws elasticache describe-replication-groups --replication-group-id n8n-cache \
    --query 'ReplicationGroups[0].Status' --output text 2>/dev/null || true)
  if [ -n "$st" ] && [ "$st" != "None" ]; then
    # só é possível apagar em `available`: se estiver criando/modificando, espera antes
    if [ "$st" != "available" ] && [ "$st" != "deleting" ]; then
      echo "Valkey em '$st': aguardando ficar available para apagar"
      aws elasticache wait replication-group-available --replication-group-id n8n-cache
    fi
    if [ "$st" != "deleting" ]; then
      aws elasticache delete-replication-group --replication-group-id n8n-cache --query 'ReplicationGroup.Status' --output text
    fi
    aws elasticache wait replication-group-deleted --replication-group-id n8n-cache
    echo "Valkey apagado"
  fi
  save REDIS_ENDPOINT ""
}

# Configura o listener 443 para o modo (idempotente, vale também para trocar de modo com o ALB já criado):
#   single: ação padrão = forward para tg-n8n; sem regras.
#   queue : regra prioridade 1 host-header $DOMAIN -> tg-n8n-main; ação padrão = resposta fixa 404.
alb_configurar_listener() {
  local policy=ELBSecurityPolicy-TLS13-1-2-2021-06 lst rule tg
  local fixed='[{"Type":"fixed-response","FixedResponseConfig":{"StatusCode":"404","ContentType":"text/plain","MessageBody":"nao encontrado"}}]'
  tg=${!TG_KEY}
  lst=$(aws elbv2 describe-listeners --load-balancer-arn "$ALB_ARN" --query 'Listeners[?Port==`443`].ListenerArn' --output text)
  if [ "$MODO" = single ]; then
    if [ -z "$lst" ]; then
      aws elbv2 create-listener --load-balancer-arn "$ALB_ARN" --protocol HTTPS --port 443 \
        --certificates CertificateArn="$CERT_ARN" --ssl-policy "$policy" \
        --default-actions Type=forward,TargetGroupArn="$tg" --query 'Listeners[0].[Port,Protocol]' --output text
    else
      aws elbv2 modify-listener --listener-arn "$lst" --default-actions Type=forward,TargetGroupArn="$tg" >/dev/null
      for rule in $(aws elbv2 describe-rules --listener-arn "$lst" --query 'Rules[?IsDefault==`false`].RuleArn' --output text); do
        aws elbv2 delete-rule --rule-arn "$rule"
      done
    fi
  else
    if [ -z "$lst" ]; then
      lst=$(aws elbv2 create-listener --load-balancer-arn "$ALB_ARN" --protocol HTTPS --port 443 \
        --certificates CertificateArn="$CERT_ARN" --ssl-policy "$policy" \
        --default-actions "$fixed" --query 'Listeners[0].ListenerArn' --output text)
    fi
    rule=$(aws elbv2 describe-rules --listener-arn "$lst" --query "Rules[?Priority=='1'].RuleArn" --output text)
    if [ -z "$rule" ]; then
      aws elbv2 create-rule --listener-arn "$lst" --priority 1 \
        --conditions "[{\"Field\":\"host-header\",\"HostHeaderConfig\":{\"Values\":[\"$DOMAIN\"]}}]" \
        --actions "[{\"Type\":\"forward\",\"TargetGroupArn\":\"$tg\"}]" --query 'Rules[0].Priority' --output text
    else
      aws elbv2 modify-rule --rule-arn "$rule" \
        --conditions "[{\"Field\":\"host-header\",\"HostHeaderConfig\":{\"Values\":[\"$DOMAIN\"]}}]" \
        --actions "[{\"Type\":\"forward\",\"TargetGroupArn\":\"$tg\"}]" >/dev/null
    fi
    aws elbv2 modify-listener --listener-arn "$lst" --default-actions "$fixed" >/dev/null
  fi
}

etapa_7() {
  modo_set "${1:-single}"
  echo ">> Etapa 7 ($MODO): ALB n8n-alb (só 443), target group $TG_NAME -- GERA CUSTO"
  load
  aws elbv2 describe-ssl-policies --names ELBSecurityPolicy-TLS13-1-2-2021-06 --query 'SslPolicies[0].Name' --output text >/dev/null
  if [ -z "${ALB_ARN:-}" ]; then
    ALB_ARN=$(aws elbv2 create-load-balancer --name n8n-alb --subnets "$SUBNET_A" "$SUBNET_B" \
      --security-groups "$SG_ALB" --scheme internet-facing --type application --ip-address-type ipv4 \
      --tags Key=Name,Value=n8n-alb --query 'LoadBalancers[0].LoadBalancerArn' --output text)
    save ALB_ARN "$ALB_ARN"
  fi
  if [ -z "${!TG_KEY:-}" ]; then
    save "$TG_KEY" "$(aws elbv2 create-target-group --name "$TG_NAME" --protocol HTTP --port 5678 --target-type instance \
      --vpc-id "$VPC_ID" --health-check-protocol HTTP --health-check-path /healthz \
      --healthy-threshold-count 2 --matcher HttpCode=200 \
      --tags Key=Name,Value="$TG_NAME" --query 'TargetGroups[0].TargetGroupArn' --output text)"
    load
  fi
  # deregistration delay de 30s (padrão é 300s): drena rápido a task antiga nos deploys
  aws elbv2 modify-target-group-attributes --target-group-arn "${!TG_KEY}" \
    --attributes Key=deregistration_delay.timeout_seconds,Value=30 >/dev/null
  alb_configurar_listener
  aws elbv2 wait load-balancer-available --load-balancer-arns "$ALB_ARN"
  save ALB_DNS "$(aws elbv2 describe-load-balancers --load-balancer-arns "$ALB_ARN" --query 'LoadBalancers[0].DNSName' --output text)"
  save ALB_ZONE_ID "$(aws elbv2 describe-load-balancers --load-balancer-arns "$ALB_ARN" --query 'LoadBalancers[0].CanonicalHostedZoneId' --output text)"
  load
  aws elbv2 describe-load-balancers --load-balancer-arns "$ALB_ARN" --query 'LoadBalancers[0].[LoadBalancerName,State.Code,Scheme]' --output text
  aws elbv2 describe-listeners --load-balancer-arn "$ALB_ARN" --query 'Listeners[].[Port,Protocol,SslPolicy]' --output text
  echo "ALB_DNS=$ALB_DNS"
}

diagnostico_service() {
  modo_set "${1:-$(modo_ativo)}"
  local svc
  for svc in $SVC_MAIN $SVC_WORKER; do
    echo "-- service $svc (status, running, desired)"
    aws ecs describe-services --cluster cluster-n8n --services "$svc" \
      --query 'services[0].[status,runningCount,desiredCount]' --output text
    aws ecs describe-services --cluster cluster-n8n --services "$svc" \
      --query 'services[0].events[:4].[createdAt,message]' --output text
  done
  echo "-- saúde dos targets ($TG_NAME)"
  if [ -n "${!TG_KEY:-}" ]; then
    aws elbv2 describe-target-health --target-group-arn "${!TG_KEY}" \
      --query 'TargetHealthDescriptions[].[Target.Id,Target.Port,TargetHealth.State,TargetHealth.Reason]' --output text
  fi
  echo "-- últimas linhas de log"
  aws logs tail /ecs/task-def-n8n --since 15m 2>&1 | tail -25
}

# Cria os services do modo ou, se já existem, aponta para a última revisão da task def, ajusta o desired
# e força novo deploy. single: 1 task atrás do ALB. queue: main (1, atrás do ALB, deploy 0/100) e
# worker (2, sem ALB, deploy 50/100 para trocar um worker por vez).
servicos_subir() {
  modo_set "$1"
  local st fam
  fam=task-def-n8n; [ "$MODO" = queue ] && fam=task-def-n8n-main
  st=$(aws ecs describe-services --cluster cluster-n8n --services "$SVC_MAIN" --query 'services[0].status' --output text)
  if [ "$st" != "ACTIVE" ]; then
    aws ecs create-service --cluster cluster-n8n --service-name "$SVC_MAIN" \
      --task-definition "$fam" --desired-count 1 --launch-type EC2 \
      --load-balancers targetGroupArn="${!TG_KEY}",containerName=n8n,containerPort=5678 \
      --health-check-grace-period-seconds 120 \
      --deployment-configuration minimumHealthyPercent=0,maximumPercent=100 \
      --availability-zone-rebalancing DISABLED \
      --query 'service.[serviceName,status,desiredCount]' --output text
  else
    aws ecs update-service --cluster cluster-n8n --service "$SVC_MAIN" --task-definition "$fam" \
      --desired-count 1 --deployment-configuration minimumHealthyPercent=0,maximumPercent=100 \
      --availability-zone-rebalancing DISABLED --force-new-deployment \
      --query 'service.[serviceName,desiredCount]' --output text
  fi
  if [ -n "$SVC_WORKER" ]; then
    st=$(aws ecs describe-services --cluster cluster-n8n --services "$SVC_WORKER" --query 'services[0].status' --output text)
    if [ "$st" != "ACTIVE" ]; then
      aws ecs create-service --cluster cluster-n8n --service-name "$SVC_WORKER" \
        --task-definition task-def-n8n-worker --desired-count 2 --launch-type EC2 \
        --deployment-configuration minimumHealthyPercent=50,maximumPercent=100 \
        --availability-zone-rebalancing DISABLED \
        --query 'service.[serviceName,status,desiredCount]' --output text
    else
      aws ecs update-service --cluster cluster-n8n --service "$SVC_WORKER" --task-definition task-def-n8n-worker \
        --desired-count 2 --deployment-configuration minimumHealthyPercent=50,maximumPercent=100 \
        --availability-zone-rebalancing DISABLED --force-new-deployment \
        --query 'service.[serviceName,desiredCount]' --output text
    fi
  fi
}

# Zera os services de um modo (se existirem) e espera estabilizar.
# Roda em subshell para não sobrescrever MODO/SVC_*/TG_* do chamador.
servicos_parar() (
  modo_set "$1"
  svc=""; ativos=""
  for svc in $SVC_MAIN $SVC_WORKER; do
    if [ "$(svc_desired "$svc")" != "0" ]; then
      aws ecs update-service --cluster cluster-n8n --service "$svc" --desired-count 0 \
        --query 'service.[serviceName,desiredCount]' --output text
      ativos="$ativos $svc"
    fi
  done
  if [ -n "$ativos" ]; then aws ecs wait services-stable --cluster cluster-n8n --services $ativos; fi
)

etapa_8() {
  modo_set "${1:-single}"
  echo ">> Etapa 8 ($MODO): services $SVC_MAIN $SVC_WORKER"
  load
  servicos_subir "$MODO"
  echo "Aguardando os services estabilizarem (até ~10 min)..."
  aws ecs wait services-stable --cluster cluster-n8n --services $SVC_MAIN $SVC_WORKER \
    && echo "services estáveis" || echo "services NÃO estabilizaram no tempo esperado"
  diagnostico_service "$MODO"
}

# Migração ÚNICA (já executada): tira o capacity provider cp-n8n do ambiente, ficando ASG + launch type EC2.
# Voltar de capacity provider de ASG para launch type é transição válida do update-service
# (strategy vazia + --force-new-deployment), sem apagar o service. Haverá indisponibilidade curta.
remover_cp() {
  echo ">> Removendo o capacity provider cp-n8n (service -> launch type EC2)"
  load
  # 1) limpar a default strategy do cluster (mantendo cp-n8n associado). Sem isso, um service sem strategy
  #    e sem launch type herda a default strategy do cluster e continua no capacity provider.
  aws ecs put-cluster-capacity-providers --cli-input-json \
    '{"cluster":"cluster-n8n","capacityProviders":["cp-n8n"],"defaultCapacityProviderStrategy":[]}' \
    --query 'cluster.[clusterName,length(defaultCapacityProviderStrategy)]' --output text
  for _ in $(seq 1 30); do
    [ "$(aws ecs describe-clusters --clusters cluster-n8n --query 'clusters[0].attachmentsStatus' --output text)" != "UPDATE_IN_PROGRESS" ] && break; sleep 5
  done
  # 2) service: criado com capacity provider (sem launch type), então "strategy vazia" falha com
  #    "No launch type to fall back to". Apagar e recriar com --launch-type EC2 (etapa 8).
  local st lt
  st=$(aws ecs describe-services --cluster cluster-n8n --services service-n8n --query 'services[0].status' --output text)
  lt=$(aws ecs describe-services --cluster cluster-n8n --services service-n8n --query 'services[0].launchType' --output text)
  if [ "$st" = "ACTIVE" ] && [ "$lt" != "EC2" ]; then
    aws ecs delete-service --cluster cluster-n8n --service service-n8n --force --query 'service.status' --output text
    aws ecs wait services-inactive --cluster cluster-n8n --services service-n8n
    etapa_8 single
  else
    echo "(service-n8n já usa launch type EC2: não será apagado)"
  fi
  aws ecs describe-services --cluster cluster-n8n --services service-n8n \
    --query 'services[0].[launchType,availabilityZoneRebalancing,runningCount,desiredCount,length(capacityProviderStrategy || `[]`)]' --output text
  if [ "$(aws ecs describe-services --cluster cluster-n8n --services service-n8n --query 'length(services[0].capacityProviderStrategy || `[]`)' --output text)" != "0" ]; then
    echo "service ainda usa capacity provider strategy; abortando antes de desassociar"; return 1
  fi
  # 3) desassociar do cluster (só é possível sem tasks usando o capacity provider) e apagar
  aws ecs put-cluster-capacity-providers --cli-input-json \
    '{"cluster":"cluster-n8n","capacityProviders":[],"defaultCapacityProviderStrategy":[]}' \
    --query 'cluster.[clusterName,length(capacityProviders)]' --output text
  for _ in $(seq 1 30); do
    [ "$(aws ecs describe-clusters --clusters cluster-n8n --query 'clusters[0].attachmentsStatus' --output text)" != "UPDATE_IN_PROGRESS" ] && break; sleep 5
  done
  aws ecs delete-capacity-provider --capacity-provider cp-n8n --query 'capacityProvider.[name,status]' --output text
  # sem managed termination protection não há motivo para proteger a instância contra scale-in
  aws autoscaling update-auto-scaling-group --auto-scaling-group-name asg-n8n --no-new-instances-protected-from-scale-in
  local iid
  iid=$(aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names asg-n8n --query 'AutoScalingGroups[0].Instances[0].InstanceId' --output text)
  aws autoscaling set-instance-protection --auto-scaling-group-name asg-n8n --instance-ids "$iid" --no-protected-from-scale-in
  diagnostico_service single
}

# Força um novo deploy dos services do modo com as configurações explícitas: deploy 0/100 no main (a task antiga
# para antes da nova subir), 50/100 no worker, e rebalanceamento de AZ DESATIVADO (o padrão de create-service seria ENABLED).
redeploy() {
  load
  modo_set "${1:-${MODO_ATIVO:-single}}"
  echo ">> Novo deploy forçado ($MODO): availability-zone-rebalancing DISABLED"
  local svc dc
  for svc in $SVC_MAIN $SVC_WORKER; do
    dc=minimumHealthyPercent=0,maximumPercent=100
    [ "$svc" = service-n8n-worker ] && dc=minimumHealthyPercent=50,maximumPercent=100
    aws ecs update-service --cluster cluster-n8n --service "$svc" \
      --deployment-configuration "$dc" \
      --availability-zone-rebalancing DISABLED --force-new-deployment \
      --query 'service.[serviceName,status,availabilityZoneRebalancing,deploymentConfiguration.minimumHealthyPercent,deploymentConfiguration.maximumPercent]' --output text
  done
  aws ecs wait services-stable --cluster cluster-n8n --services $SVC_MAIN $SVC_WORKER \
    && echo "services estáveis" || echo "services NÃO estabilizaram no tempo esperado"
  timeout 300 aws elbv2 wait target-in-service --target-group-arn "${!TG_KEY}" && echo "target in service" || echo "target NÃO ficou in service"
  diagnostico_service "$MODO"
}

etapa_9() {
  echo ">> Etapa 9: alias Route 53 $DOMAIN -> n8n-alb"
  load
  local batch; batch=$(mktemp)
  cat > "$batch" <<EOF
{"Comment":"alias n8n -> n8n-alb","Changes":[{"Action":"UPSERT","ResourceRecordSet":{"Name":"$DOMAIN","Type":"A","AliasTarget":{"HostedZoneId":"$ALB_ZONE_ID","DNSName":"$ALB_DNS","EvaluateTargetHealth":false}}}]}
EOF
  aws route53 change-resource-record-sets --hosted-zone-id "$ZONE_ID" --change-batch "file://$batch" \
    --query 'ChangeInfo.Status' --output text
  rm -f "$batch"
}

rds_status() { aws rds describe-db-instances --db-instance-identifier n8n --query 'DBInstances[0].DBInstanceStatus' --output text; }

# Zera TODOS os services do cluster (single, queue ou qualquer outro) e espera estabilizar
servicos_parar_todos() {
  local arn svc ativos=""
  for arn in $(aws ecs list-services --cluster cluster-n8n --query 'serviceArns[]' --output text); do
    svc=${arn##*/}
    if [ "$(svc_desired "$svc")" != "0" ]; then
      aws ecs update-service --cluster cluster-n8n --service "$svc" --desired-count 0 \
        --query 'service.[serviceName,desiredCount]' --output text
      ativos="$ativos $svc"
    fi
  done
  if [ -n "$ativos" ]; then aws ecs wait services-stable --cluster cluster-n8n --services $ativos; fi
}

# Apaga o ALB n8n-alb se existir (achado pelo nome na AWS, não só pelo .state)
alb_apagar() {
  local arn
  arn=$(aws elbv2 describe-load-balancers --names n8n-alb --query 'LoadBalancers[0].LoadBalancerArn' --output text 2>/dev/null || true)
  if [ -n "$arn" ] && [ "$arn" != "None" ]; then
    aws elbv2 delete-load-balancer --load-balancer-arn "$arn"
    aws elbv2 wait load-balancers-deleted --load-balancer-arns "$arn"
    echo "ALB apagado"
  fi
  save ALB_ARN ""; save ALB_DNS ""; save ALB_ZONE_ID ""
}

# Para o RDS (não apaga). Se estiver iniciando/modificando, espera ficar available antes de parar.
rds_parar() {
  local st; st=$(rds_status)
  case "$st" in
    stopped|stopping) ;;
    available) ;;
    *) echo "RDS em '$st': aguardando ficar available para parar"
       aws rds wait db-instance-available --db-instance-identifier n8n ;;
  esac
  if [ "$(rds_status)" = "available" ]; then
    aws rds stop-db-instance --db-instance-identifier n8n --query 'DBInstance.DBInstanceStatus' --output text
  fi
  echo "Aguardando o RDS parar..."
  for _ in $(seq 1 60); do [ "$(rds_status)" = "stopped" ] && break; sleep 10; done
  echo "RDS: $(rds_status)"
}

# Desliga TUDO que estiver ligado nesta infra, independente de ter sido ligado em single ou queue:
#   todos os services do cluster -> 0 tasks; ASG -> 0 (a EC2 é stateless, o estado do n8n está no RDS); alias do
#   Route 53 e ALB apagados (ALB não pode ser parado); Valkey APAGADO (não pode ser parado; a fila é transitória);
#   RDS PARADO (não apagado). Fica: cluster, services (desired 0), task defs, LT, ASG, TGs, SGs, ACM, logs,
#   subnet/parameter group do Valkey. Não recebe modo; é seguro rodar com qualquer parte já desligada.
# ATENÇÃO: o RDS parado reinicia sozinho após 7 dias (volta a cobrar): rode `desligar` de novo se não retomar.
desligar() {
  if [ -n "${1:-}" ]; then echo "(desligar não recebe modo: desliga tudo; argumento '$1' ignorado)"; fi
  echo ">> Desligando TUDO: services 0, ASG 0, apagar alias+ALB, apagar Valkey, parar RDS"
  load
  servicos_parar_todos

  aws autoscaling update-auto-scaling-group --auto-scaling-group-name asg-n8n --min-size 0 --desired-capacity 0
  echo "Aguardando a EC2 do ASG terminar..."
  for _ in $(seq 1 60); do
    [ "$(aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names asg-n8n --query 'length(AutoScalingGroups[0].Instances)' --output text)" = "0" ] && break; sleep 10
  done

  # alias do Route 53 (apagar com o valor exato existente, antes do ALB, para não ficar DNS apontando para o nada)
  local rec batch
  rec=$(aws route53 list-resource-record-sets --hosted-zone-id "$ZONE_ID" \
    --query "ResourceRecordSets[?Name=='${DOMAIN}.' && Type=='A'] | [0]" --output json)
  if [ "$rec" != "null" ]; then
    batch=$(mktemp)
    printf '%s' "$rec" | python3 -I -c 'import sys,json; print(json.dumps({"Changes":[{"Action":"DELETE","ResourceRecordSet":json.load(sys.stdin)}]}))' > "$batch"
    aws route53 change-resource-record-sets --hosted-zone-id "$ZONE_ID" --change-batch "file://$batch" \
      --query 'ChangeInfo.Status' --output text
    rm -f "$batch"
  else
    echo "(alias de $DOMAIN já não existe)"
  fi

  alb_apagar
  valkey_apagar
  save MODO_ATIVO ""
  rds_parar
}

# Religa o modo escolhido (single ou queue). O outro modo é parado antes. Reaproveita TGs, SGs, ACM, LT, ASG e RDS.
# Ordem: parar o outro modo -> RDS -> (queue: Valkey + task defs novas) -> ALB/listener -> alias
#        -> EC2 do tipo do modo (ASG 1/1/1) -> services.
# queue: o endpoint do Valkey muda a cada recriação, por isso as task defs são re-registradas a cada ligar.
ligar() {
  modo_set "${1:-}"
  echo ">> Ligando modo $MODO: RDS, ALB, alias, EC2 ($INSTANCE_TYPE) e services"
  load
  servicos_parar "$OUTRO"
  etapa_ssm   # primeiro, antes de qualquer recurso pago: falha cedo se faltar permissão/role/segredo
  # RDS já existente (criado na etapa 4): aqui só é ligado. Se não existir, aborta em vez de criar outro.
  aws rds describe-db-instances --db-instance-identifier n8n >/dev/null 2>&1 \
    || { echo "RDS 'n8n' não existe: o ligar não cria banco. Rode a etapa 4 conscientemente se for o caso."; return 1; }
  if [ "$(rds_status)" = "stopped" ]; then aws rds start-db-instance --db-instance-identifier n8n --query 'DBInstance.DBInstanceStatus' --output text; fi
  aws rds wait db-instance-available --db-instance-identifier n8n
  if [ "$MODO" = queue ]; then etapa_q1; fi
  etapa_6 "$MODO"   # sempre registra revisão nova: referencia o SSM e (queue) o endpoint novo do Valkey
  etapa_7 "$MODO"
  etapa_9
  asg_aplicar_tipo "$INSTANCE_TYPE"
  aws autoscaling update-auto-scaling-group --auto-scaling-group-name asg-n8n --min-size 1 --desired-capacity 1 --max-size 1
  echo "Aguardando a EC2 registrar no cluster..."
  local iid ci=""
  for _ in $(seq 1 40); do
    iid=$(aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names asg-n8n --query 'AutoScalingGroups[0].Instances[0].InstanceId' --output text)
    if [ "$iid" != "None" ]; then
      ci=$(aws ecs list-container-instances --cluster cluster-n8n --filter "ec2InstanceId == $iid" --query 'containerInstanceArns[0]' --output text)
      [ "$ci" != "None" ] && break
    fi
    sleep 10
  done
  [ -n "$ci" ] && [ "$ci" != "None" ] || { echo "EC2 não registrou no cluster a tempo"; return 1; }
  aws ecs describe-container-instances --cluster cluster-n8n --container-instances "$ci" \
    --query 'containerInstances[0].[status,agentConnected,remainingResources[?name==`MEMORY`].integerValue|[0]]' --output text
  servicos_subir "$MODO"
  save MODO_ATIVO "$MODO"
  aws ecs wait services-stable --cluster cluster-n8n --services $SVC_MAIN $SVC_WORKER \
    && echo "services estáveis" || echo "services NÃO estabilizaram no tempo esperado"
  load
  timeout 300 aws elbv2 wait target-in-service --target-group-arn "${!TG_KEY}" && echo "target in service" || echo "target NÃO ficou in service"
  taskdefs_limpar_modo "$MODO"
  diagnostico_service "$MODO"
}

# Remove as revisões antigas (com segredo em texto claro) das famílias do modo
taskdefs_limpar_modo() {
  case "$1" in
    single) taskdef_limpar_antigas task-def-n8n ;;
    queue)  taskdef_limpar_antigas task-def-n8n-main; taskdef_limpar_antigas task-def-n8n-worker ;;
  esac
}

# Aplica no ambiente JÁ LIGADO a configuração atual das task defs (ex.: migração dos segredos para o SSM):
# garante os parâmetros, registra revisão nova, aponta os services do modo ativo para ela (novo deploy),
# espera estabilizar e apaga as revisões antigas. Causa ~1 min de indisponibilidade (deploy 0/100 no main).
reaplicar() {
  load
  modo_set "${1:-${MODO_ATIVO:-}}"
  echo ">> Reaplicando task defs no modo $MODO (novo deploy)"
  etapa_ssm
  etapa_6 "$MODO"
  load
  servicos_subir "$MODO"
  aws ecs wait services-stable --cluster cluster-n8n --services $SVC_MAIN $SVC_WORKER \
    && echo "services estáveis" || echo "services NÃO estabilizaram no tempo esperado"
  timeout 300 aws elbv2 wait target-in-service --target-group-arn "${!TG_KEY}" && echo "target in service" || echo "target NÃO ficou in service"
  taskdefs_limpar_modo "$MODO"
  diagnostico_service "$MODO"
}

# Inventário somente leitura do que gera custo (o script carrega suas variáveis sozinho).
status() {
  echo ">> Status (somente leitura)"
  load
  echo "Modo ativo: ${MODO_ATIVO:-nenhum}"
  echo "RDS:      $(rds_status)"
  echo "Valkey:   $(aws elasticache describe-replication-groups --replication-group-id n8n-cache --query 'ReplicationGroups[0].[Status,CacheNodeType]' --output text 2>/dev/null || echo inexistente)"
  echo "ALB:      $(aws elbv2 describe-load-balancers --query 'LoadBalancers[].[LoadBalancerName,State.Code]' --output text)"
  echo "EC2:      $(aws ec2 describe-instances --filters Name=instance-state-name,Values=pending,running,stopping,stopped --query 'Reservations[].Instances[].[InstanceId,InstanceType,State.Name]' --output text)"
  echo "EBS:      $(aws ec2 describe-volumes --query 'Volumes[].[VolumeId,Size,State]' --output text)"
  echo "NAT:      $(aws ec2 describe-nat-gateways --filter Name=state,Values=available,pending --query 'NatGateways[].NatGatewayId' --output text)"
  echo "ASG:      $(aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names asg-n8n --query 'AutoScalingGroups[0].[MinSize,DesiredCapacity,MaxSize,length(Instances)]' --output text)"
  local svc
  for svc in service-n8n service-n8n-main service-n8n-worker; do
    echo "$svc: $(aws ecs describe-services --cluster cluster-n8n --services "$svc" --query 'services[0].[status,desiredCount,runningCount]' --output text)"
  done
  echo "Alias:    $(aws route53 list-resource-record-sets --hosted-zone-id "$ZONE_ID" --query "ResourceRecordSets[?Name=='${DOMAIN}.' && Type=='A'].Type" --output text)"
  echo "ACM:      $(aws acm describe-certificate --certificate-arn "$CERT_ARN" --query 'Certificate.Status' --output text)"
}

case "${1:-}" in
  1|1-descobertas) etapa_1 ;;
  2|2-acm)         etapa_2 ;;
  3|3-sgs)         etapa_3 ;;
  4|4-rds)         etapa_4 ;;
  5|5-ecs)         etapa_5 ;;
  5b|5b-asg)       etapa_5b ;;
  6|6-taskdef)     etapa_6 "${2:-single}" ;;
  7|7-alb)         etapa_7 "${2:-single}" ;;
  8|8-service)     etapa_8 "${2:-single}" ;;
  9|9-dns)         etapa_9 ;;
  q1|q1-cache)     etapa_q1 ;;
  ssm|ssm-secrets) etapa_ssm "${2:-}" ;;
  reaplicar)       reaplicar "${2:-}" ;;
  limpar-taskdefs) load; taskdefs_limpar_modo "${2:?informe o modo: single ou queue}" ;;
  remover-cp)      remover_cp ;;
  redeploy)        redeploy "${2:-}" ;;
  desligar)        desligar "${2:-}" ;;
  ligar)           ligar "${2:-}" ;;
  status)          status ;;
  diag)            load; diagnostico_service "${2:-$(modo_ativo)}" ;;
  *) echo "Uso: $0 <1-descobertas|2-acm|3-sgs|4-rds|5-ecs|5b-asg|6-taskdef [modo]|7-alb [modo]|8-service [modo]|9-dns|q1-cache|ssm-secrets [forcar]|reaplicar [modo]|remover-cp|redeploy [modo]|desligar|ligar <single|queue>|status|diag [modo]>"; exit 1 ;;
esac
