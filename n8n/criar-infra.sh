#!/usr/bin/env bash
# Provisiona o n8n na AWS (ECS + EC2 + ALB + RDS) via AWS CLI.
# Plano: n8n-ha-single-mode.md
# Uso:   ./criar-infra.sh <etapa>      (1-descobertas | 2-acm | 3-sgs | ...)
# Segredos vêm do n8n/.env (nunca versionado). IDs não secretos ficam em n8n/.state.
set -euo pipefail
cd "$(dirname "$0")"

set -a; source .env; set +a
export AWS_PROFILE AWS_REGION AWS_DEFAULT_REGION="$AWS_REGION"

STATE=.state
touch "$STATE"
save() { grep -v "^$1=" "$STATE" > "$STATE.tmp" || true; echo "$1=$2" >> "$STATE.tmp"; mv "$STATE.tmp" "$STATE"; }
load() { set +u; source "$STATE"; set -u; }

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

etapa_5b() {
  echo ">> Etapa 5b: launch template lt-n8n + Auto Scaling group asg-n8n (sem capacity provider) -- GERA CUSTO"
  load
  local ud lt
  ud=$(printf '#!/bin/bash\necho ECS_CLUSTER=cluster-n8n >> /etc/ecs/ecs.config\n' | base64 -w0)

  # Launch template: AMI ECS-optimized AL2023 resolvida via SSM (sempre a mais recente recomendada),
  # IMDSv2 obrigatório, disco gp3, IP público (VPC default, sem NAT) e SG n8n-ec2.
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
  if [ "$(aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names asg-n8n --query 'length(AutoScalingGroups)' --output text)" = "0" ]; then
    aws autoscaling create-auto-scaling-group --auto-scaling-group-name asg-n8n \
      --launch-template 'LaunchTemplateName=lt-n8n,Version=$Latest' \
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

etapa_6() {
  echo ">> Etapa 6: task definition task-def-n8n (memoryReservation 650, sem memory/cpu de task)"
  load
  export RDS_ENDPOINT
  command -v envsubst >/dev/null || { echo "envsubst não encontrado"; exit 1; }
  local out; out=$(mktemp); chmod 600 "$out"
  envsubst '${N8N_IMAGE} ${RDS_ENDPOINT} ${DB_POSTGRESDB_USER} ${DB_POSTGRESDB_PASSWORD} ${N8N_ENCRYPTION_KEY} ${DOMAIN}' \
    < task-def-n8n.json > "$out"
  if grep -q '\${' "$out"; then echo "ERRO: placeholder não substituído"; rm -f "$out"; exit 1; fi
  aws ecs register-task-definition --cli-input-json "file://$out" \
    --query 'taskDefinition.[family,revision,status]' --output text
  rm -f "$out"
  echo "-- conferência (task: cpu/memory devem ser None; container: memory None, memoryReservation 650)"
  aws ecs describe-task-definition --task-definition task-def-n8n \
    --query 'taskDefinition.[cpu,memory,containerDefinitions[0].memory,containerDefinitions[0].memoryReservation,containerDefinitions[0].image,networkMode]' --output text
}

etapa_7() {
  echo ">> Etapa 7: ALB n8n-alb (só 443), target group tg-n8n -- GERA CUSTO"
  load
  local policy=ELBSecurityPolicy-TLS13-1-2-2021-06
  aws elbv2 describe-ssl-policies --names "$policy" --query 'SslPolicies[0].Name' --output text >/dev/null
  if [ -z "${ALB_ARN:-}" ]; then
    ALB_ARN=$(aws elbv2 create-load-balancer --name n8n-alb --subnets "$SUBNET_A" "$SUBNET_B" \
      --security-groups "$SG_ALB" --scheme internet-facing --type application --ip-address-type ipv4 \
      --tags Key=Name,Value=n8n-alb --query 'LoadBalancers[0].LoadBalancerArn' --output text)
    save ALB_ARN "$ALB_ARN"
  fi
  if [ -z "${TG_ARN:-}" ]; then
    TG_ARN=$(aws elbv2 create-target-group --name tg-n8n --protocol HTTP --port 5678 --target-type instance \
      --vpc-id "$VPC_ID" --health-check-protocol HTTP --health-check-path /healthz \
      --healthy-threshold-count 2 --matcher HttpCode=200 \
      --tags Key=Name,Value=tg-n8n --query 'TargetGroups[0].TargetGroupArn' --output text)
    save TG_ARN "$TG_ARN"
  fi
  # deregistration delay de 30s (padrão é 300s): drena rápido a task antiga nos deploys
  aws elbv2 modify-target-group-attributes --target-group-arn "$TG_ARN" \
    --attributes Key=deregistration_delay.timeout_seconds,Value=30 >/dev/null
  if [ -z "$(aws elbv2 describe-listeners --load-balancer-arn "$ALB_ARN" --query 'Listeners[?Port==`443`].ListenerArn' --output text)" ]; then
    aws elbv2 create-listener --load-balancer-arn "$ALB_ARN" --protocol HTTPS --port 443 \
      --certificates CertificateArn="$CERT_ARN" --ssl-policy "$policy" \
      --default-actions Type=forward,TargetGroupArn="$TG_ARN" --query 'Listeners[0].[Port,Protocol]' --output text
  fi
  aws elbv2 wait load-balancer-available --load-balancer-arns "$ALB_ARN"
  save ALB_DNS "$(aws elbv2 describe-load-balancers --load-balancer-arns "$ALB_ARN" --query 'LoadBalancers[0].DNSName' --output text)"
  save ALB_ZONE_ID "$(aws elbv2 describe-load-balancers --load-balancer-arns "$ALB_ARN" --query 'LoadBalancers[0].CanonicalHostedZoneId' --output text)"
  load
  aws elbv2 describe-load-balancers --load-balancer-arns "$ALB_ARN" --query 'LoadBalancers[0].[LoadBalancerName,State.Code,Scheme]' --output text
  aws elbv2 describe-listeners --load-balancer-arn "$ALB_ARN" --query 'Listeners[].[Port,Protocol,SslPolicy]' --output text
  echo "ALB_DNS=$ALB_DNS"
}

diagnostico_service() {
  echo "-- eventos do service"
  aws ecs describe-services --cluster cluster-n8n --services service-n8n \
    --query 'services[0].[status,runningCount,desiredCount]' --output text
  aws ecs describe-services --cluster cluster-n8n --services service-n8n \
    --query 'services[0].events[:6].[createdAt,message]' --output text
  echo "-- saúde dos targets"
  aws elbv2 describe-target-health --target-group-arn "$TG_ARN" \
    --query 'TargetHealthDescriptions[].[Target.Id,Target.Port,TargetHealth.State,TargetHealth.Reason]' --output text
  echo "-- últimas linhas de log"
  aws logs tail /ecs/task-def-n8n --since 15m 2>&1 | tail -25
}

etapa_8() {
  echo ">> Etapa 8: service-n8n (1 task, grace 120s, deploy min 0% / max 100%)"
  load
  if [ "$(aws ecs describe-services --cluster cluster-n8n --services service-n8n --query 'services[0].status' --output text)" != "ACTIVE" ]; then
    aws ecs create-service --cluster cluster-n8n --service-name service-n8n \
      --task-definition task-def-n8n --desired-count 1 --launch-type EC2 \
      --load-balancers targetGroupArn="$TG_ARN",containerName=n8n,containerPort=5678 \
      --health-check-grace-period-seconds 120 \
      --deployment-configuration minimumHealthyPercent=0,maximumPercent=100 \
      --availability-zone-rebalancing DISABLED \
      --query 'service.[serviceName,status,desiredCount]' --output text
  else
    echo "(service-n8n já existe)"
  fi
  echo "Aguardando o service estabilizar (até ~10 min)..."
  aws ecs wait services-stable --cluster cluster-n8n --services service-n8n \
    && echo "service estável" || echo "service NÃO estabilizou no tempo esperado"
  diagnostico_service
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
    etapa_8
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
  diagnostico_service
}

# Força um novo deploy do service com as configurações explícitas: deploy 0/100 (a task antiga para antes
# da nova subir) e rebalanceamento de AZ DESATIVADO (o padrão de create-service seria ENABLED).
redeploy() {
  echo ">> Novo deploy forçado: min 0% / max 100%, availability-zone-rebalancing DISABLED"
  load
  aws ecs update-service --cluster cluster-n8n --service service-n8n \
    --deployment-configuration minimumHealthyPercent=0,maximumPercent=100 \
    --availability-zone-rebalancing DISABLED --force-new-deployment \
    --query 'service.[serviceName,status,availabilityZoneRebalancing,deploymentConfiguration.minimumHealthyPercent,deploymentConfiguration.maximumPercent]' --output text
  aws ecs wait services-stable --cluster cluster-n8n --services service-n8n \
    && echo "service estável" || echo "service NÃO estabilizou no tempo esperado"
  timeout 300 aws elbv2 wait target-in-service --target-group-arn "$TG_ARN" && echo "target in service" || echo "target NÃO ficou in service"
  diagnostico_service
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

# Desliga o que gera custo, preservando o necessário para retomar com `./criar-infra.sh ligar`:
#   service -> 0 tasks; ASG -> 0 (a EC2 é stateless, o estado do n8n está no RDS); alias do Route 53 e ALB apagados
#   (ALB não pode ser parado); RDS PARADO (não apagado). Fica: cluster, service, task def, LT, ASG, TG, SGs, ACM, logs.
# ATENÇÃO: o RDS parado reinicia sozinho após 7 dias (volta a cobrar): pare de novo ou rode `desligar` outra vez.
desligar() {
  echo ">> Desligando: service 0, ASG 0, apagar alias+ALB, parar RDS"
  load
  aws ecs update-service --cluster cluster-n8n --service service-n8n --desired-count 0 \
    --query 'service.[serviceName,desiredCount]' --output text
  aws ecs wait services-stable --cluster cluster-n8n --services service-n8n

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

  if [ -n "${ALB_ARN:-}" ]; then
    aws elbv2 delete-load-balancer --load-balancer-arn "$ALB_ARN"
    aws elbv2 wait load-balancers-deleted --load-balancer-arns "$ALB_ARN"
    save ALB_ARN ""; save ALB_DNS ""; save ALB_ZONE_ID ""
    echo "ALB apagado"
  fi

  if [ "$(rds_status)" = "available" ]; then
    aws rds stop-db-instance --db-instance-identifier n8n --query 'DBInstance.DBInstanceStatus' --output text
  fi
  echo "Aguardando o RDS parar..."
  for _ in $(seq 1 60); do [ "$(rds_status)" = "stopped" ] && break; sleep 10; done
  echo "RDS: $(rds_status)"
}

# Religa tudo: RDS -> ALB/listener -> alias -> EC2 (ASG 1/1/1) -> service 1. Reaproveita TG, SGs, ACM, LT, ASG, service e task def.
ligar() {
  echo ">> Ligando: RDS, ALB, alias, EC2 e service"
  load
  if [ "$(rds_status)" = "stopped" ]; then aws rds start-db-instance --db-instance-identifier n8n --query 'DBInstance.DBInstanceStatus' --output text; fi
  aws rds wait db-instance-available --db-instance-identifier n8n
  etapa_7
  etapa_9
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
  aws ecs update-service --cluster cluster-n8n --service service-n8n --desired-count 1 --force-new-deployment \
    --query 'service.[serviceName,desiredCount]' --output text
  aws ecs wait services-stable --cluster cluster-n8n --services service-n8n \
    && echo "service estável" || echo "service NÃO estabilizou no tempo esperado"
  timeout 300 aws elbv2 wait target-in-service --target-group-arn "$TG_ARN" && echo "target in service" || echo "target NÃO ficou in service"
  diagnostico_service
}

case "${1:-}" in
  1|1-descobertas) etapa_1 ;;
  2|2-acm)         etapa_2 ;;
  3|3-sgs)         etapa_3 ;;
  4|4-rds)         etapa_4 ;;
  5|5-ecs)         etapa_5 ;;
  5b|5b-asg)       etapa_5b ;;
  6|6-taskdef)     etapa_6 ;;
  7|7-alb)         etapa_7 ;;
  8|8-service)     etapa_8 ;;
  9|9-dns)         etapa_9 ;;
  remover-cp)      remover_cp ;;
  redeploy)        redeploy ;;
  desligar)        desligar ;;
  ligar)           ligar ;;
  diag)            load; diagnostico_service ;;
  *) echo "Uso: $0 <1-descobertas|2-acm|3-sgs|4-rds|5-ecs|5b-asg|6-taskdef|7-alb|8-service|9-dns|remover-cp|redeploy|desligar|ligar|diag>"; exit 1 ;;
esac
