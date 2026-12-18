# Plano: n8n na AWS (ECS + EC2 + ALB + RDS) — `n8n-ha-single-mode`

> Status: **PLANEJAMENTO. Nada foi criado na AWS nem no repositório além deste arquivo.**
> Região: `us-east-2` · Profile AWS CLI: `n8n` · Domínio: `n8n.bcv.dev.br`
>
> **Atualização:** o `criar-infra.sh` agora suporta os dois modos (`single` e `queue`, ver `n8n-queue-mode.md`).
> Onde este documento diz `./criar-infra.sh ligar`, leia **`./criar-infra.sh ligar single`**; `desligar` continua valendo
> e **não recebe modo**: desliga tudo que estiver ligado, de single ou de queue. `redeploy` e `diag` aceitam o modo e assumem o
> modo ativo (gravado pelo `ligar`); `6-taskdef`, `7-alb` e `8-service` aceitam o modo e assumem `single` por padrão.

## 1. Objetivo e escopo

Hospedar o n8n (automação de workflows) na AWS seguindo o diagrama de arquitetura da atividade,
em ECS com cluster de instância EC2, ALB com HTTPS, RDS PostgreSQL, certificado ACM wildcard e DNS no Route 53.

**"single mode"** = o n8n roda em modo instância única (um processo faz editor, webhooks e execuções).
Fica fora do escopo o *queue mode* (Redis + workers), Multi-AZ no RDS, escalonamento dinâmico (o Auto Scaling group existe só para manter 1 instância saudável, com min=desired=max=1) e Secrets Manager
(regras de simplicidade em `.claude/rules/infraestrutura.md`).
Atenção ao nome: com 1 EC2 e RDS single-AZ **não há alta disponibilidade real**; o "ha" do nome do arquivo é só convenção da atividade.

Fora do escopo agora: `bia.bcv.dev.br` (só o `n8n.bcv.dev.br` é criado).

## 2. Arquitetura

```
USER ─► Route 53 (n8n.bcv.dev.br, alias) ─► ALB n8n-alb (só :443, cert ACM *.bcv.dev.br)
                                              └─► Target group tg-n8n (health: /healthz)
                                                    └─► ASG asg-n8n (launch template lt-n8n)
                                                          └─► EC2 t3.micro n8n-ec2  (cluster-n8n)
                                                          └─ service-n8n ─ task-def-n8n ─ container n8n:5678
                                                                              └─► RDS PostgreSQL "n8n" (db.t3.micro, single-AZ)
VPC default · subnets us-east-2a e us-east-2b
```

## 3. Decisões fechadas

| Item | Decisão |
|---|---|
| Região / rede | `us-east-2`, **VPC default**, subnets das zonas **a** e **b** |
| Execução | **AWS CLI**, profile **`n8n`** (`--profile n8n --region us-east-2` em todo comando) |
| Orquestração | **ECS** com EC2 (não EKS, não Fargate) |
| Cluster | `cluster-n8n` |
| Task definition | `task-def-n8n` |
| Service | `service-n8n` |
| ALB | `n8n-alb`, **somente listener 443** (sem porta 80, sem redirect) |
| Target group | `tg-n8n`, com **deregistration delay de 30 s** (`deregistration_delay.timeout_seconds=30`; o padrão é 300 s) |
| Imagem | `n8nio/n8n:2.48.8` do **Docker Hub** (tag fixa; `stable` == `latest` == 2.48.8 em 2026-11-23; `2.49.5` é beta) |
| Memória do container | **650 MB, soft limit** (`memoryReservation`), ver seção 6 |
| RDS | novo, identificador **`n8n`**, PostgreSQL, db.t3.micro, single-AZ, **20 GB** de armazenamento, **sem backup** (`--backup-retention-period 0`) |
| ACM | certificado **wildcard** `*.bcv.dev.br`, validação DNS |
| Route 53 | hosted zone `bcv.dev.br` **já existe** |
| Credenciais | pasta `n8n/` na raiz do repo, arquivo `n8n/.env` com a senha do BD gerada previamente |
| Usuário do BD | usuário master do RDS (simplicidade) |
| Persistência | `N8N_ENCRYPTION_KEY` fixa no `.env`, sem volume |
| EC2 | t3.micro `n8n-ec2`, criada por **launch template `lt-n8n` + Auto Scaling group `asg-n8n`** (min=desired=max=1, subnets 2a e 2b, health check EC2), nunca avulsa com `run-instances` |
| Capacity provider | **Não usar.** Decisão: **ASG + launch type EC2**. A instância do ASG entra no cluster pelo `ECS_CLUSTER` do user data e o `service-n8n` usa `--launch-type EC2`. Com min=desired=max=1 o managed scaling não teria o que fazer; abre-se mão só da drenagem automática do managed draining ao substituir a instância (aceito: instância única, indisponibilidade curta de qualquer forma). O ASG **não** tem proteção contra scale-in |
| Deploy do service | `deploymentConfiguration` **min 0% / max 100%** (estratégia `ROLLING`): a task antiga é parada e drenada antes de a nova subir. **Rebalanceamento de AZ do service desativado**: `--availability-zone-rebalancing DISABLED` explícito (segundo a ajuda do `create-service`, se omitido o padrão na criação é `ENABLED`) |
| Launch template | AMI via `resolve:ssm:` (sempre a ECS-optimized AL2023 mais recente), IMDSv2 obrigatório (`HttpTokens=required`, hop limit 2), root `/dev/xvda` gp3 30 GB **criptografado**, IP público, SG `n8n-ec2`, instance profile `ecsInstanceRole`, user data `ECS_CLUSTER=cluster-n8n`, tag `Name=n8n-ec2` |
| AMI da EC2 | **ECS-optimized Amazon Linux 2023** (x86_64, pois a t3.micro é x86), a **mais atual possível**: resolvida na hora da criação pelo parâmetro SSM `recommended` (não fixar ID antigo) |

## 4. Pré-requisitos

1. **Profile `n8n` ainda não existe** (hoje só há `default` e `formacaoaws`). Criar e logar: `aws login --profile n8n`
   (ou `aws configure sso --profile n8n`). Confirmar que aponta para a conta que contém a hosted zone `bcv.dev.br`:
   `aws sts get-caller-identity --profile n8n --region us-east-2`.
   **Permissões do usuário `n8n`** (políticas gerenciadas da AWS, sem granularidade fina; nomes e conteúdo conferidos na documentação oficial via Context7):

   | Política gerenciada | Para quê |
   |---|---|
   | `AmazonEC2FullAccess` | EC2 (launch template, security groups, describe da VPC/subnets) + `autoscaling:*` (ASG) + `elasticloadbalancing:*` (ALB, target group, listener) + CloudWatch; cria o service-linked role do Auto Scaling |
   | `AmazonECS_FullAccess` | `ecs:*` (cluster, task definition, service) |
   | `AmazonRDSFullAccess` | RDS (instância, subnet group) |
   | `AWSCertificateManagerFullAccess` | ACM (certificado wildcard) |
   | `AmazonRoute53FullAccess` | registros DNS (validação ACM e alias do ALB) |
   | `CloudWatchLogsFullAccess` | criar/apagar o log group `/ecs/task-def-n8n` e ler logs |
   | `AmazonSSMReadOnlyAccess` | ler o parâmetro SSM público da AMI ECS-optimized |
   | `SignInLocalDevelopmentAccess` | permite o `aws login --profile n8n` para usuário IAM (`signin:AuthorizeOAuth2Access` e `signin:CreateOAuth2Token`); exige AWS CLI >= 2.32.0. Desnecessária se usar access key (`aws configure`) |
   | `IAMFullAccess` | `iam:PassRole` para a instância usar o `ecsInstanceRole` e, se ele não existir, criar role + instance profile (`AmazonEC2ContainerServiceforEC2Role`); também cobre os service-linked roles. **Ampla (permite escalar privilégio): remover ao fim da implementação** |

   - Não usar `AdministratorAccess`. O `ElasticLoadBalancingFullAccess` não é necessário: o ELB já vem em `AmazonEC2FullAccess`.
   - Alternativa à `IAMFullAccess`: criar manualmente o `ecsInstanceRole` + instance profile e conceder só `iam:PassRole` (exige política própria, não gerenciada).
   - O profile `n8n` precisa ser configurado na máquina **sem expor chaves na conversa**: `aws login --profile n8n` ou `aws configure --profile n8n` rodado no seu terminal.
2. **Proteger segredos no git:** o `.gitignore` atual só ignora `/.env` (raiz). Adicionar `n8n/.env` **antes** de criar o arquivo.
3. Descobrir (somente leitura): ID da VPC default, subnets default de `us-east-2a` e `us-east-2b` (e se `MapPublicIpOnLaunch` é true),
   ID da hosted zone `bcv.dev.br`, se `ecsInstanceRole` + instance profile já existem, versões de PostgreSQL disponíveis no RDS.
4. Ferramentas locais: `aws` CLI v2, `openssl`, `envsubst`, `curl`.

## 5. Estrutura da pasta `n8n/`

| Arquivo | Conteúdo | Versionado |
|---|---|---|
| `n8n-ha-single-mode.md` | este plano | sim |
| `.env` | segredos reais (permissão `600`) | **não** (gitignore) |
| `.env.example` | mesmas chaves, sem valores | sim |
| `task-def-n8n.json` | template da task definition com `${VARIAVEIS}` | sim |
| `criar-infra.sh` | comandos AWS CLI em ordem | sim |
| `destruir-infra.sh` | teardown em ordem inversa | sim |

**Regra: este documento (e qualquer arquivo versionado) NUNCA contém senha, usuário do banco, chave ou outro valor de credencial.**
Só os **nomes** das variáveis aparecem aqui; os valores existem apenas no `n8n/.env` local (gerado com `openssl`,
sem caracteres especiais que quebrem shell/URL) e nunca são impressos em logs ou na conversa.

Variáveis do `.env` (somente nomes):

- Configuração: `AWS_PROFILE`, `AWS_REGION`, `DOMAIN`, `N8N_IMAGE`
- Credenciais (valores só no `.env`): `DB_POSTGRESDB_USER`, `DB_POSTGRESDB_PASSWORD`, `N8N_ENCRYPTION_KEY`

`N8N_ENCRYPTION_KEY` foi incluída além da senha do BD: sem chave fixa, o n8n gera uma aleatória
e as credenciais salvas ficam ilegíveis se a task for recriada.

## 6. Task definition: memória (ATENÇÃO)

- Usar **somente `memoryReservation: 650`** no container (soft limit, em MiB).
- **NÃO** definir `memory` nem `cpu` no **nível da task**: esses campos são do Fargate (task size). Aqui o launch type é EC2.
- **NÃO** definir `memory` (hard limit) no container.
- Segundo a ajuda oficial do AWS CLI (`aws ecs register-task-definition help`): `memoryReservation` é o soft limit;
  o container pode consumir mais que isso, até o hard limit (se houver) ou toda a memória disponível da instância.
  Sem memória no nível da task, é obrigatório definir `memory` e/ou `memoryReservation` no container.
- O ECS usa esse valor no *placement*: 650 MiB são reservados na instância. A t3.micro (1 GiB) comporta **uma** task de 650,
  não duas (por isso a estratégia de deploy da seção 7, passo 9).
- Risco: sem hard limit, um vazamento de memória no n8n pode afetar a instância inteira (inclusive o agente ECS).
  Monitorar; se ocorrer, adicionar `memory` (hard) acima de 650.
- Conferir após registrar: `aws ecs describe-container-instances` (campo `remainingResources` de MEMORY).

Template `task-def-n8n.json` (as variáveis `${...}` são preenchidas por `envsubst` a partir do `.env` e do endpoint do RDS;
o arquivo renderizado NUNCA é versionado):

```json
{
  "family": "task-def-n8n",
  "networkMode": "bridge",
  "requiresCompatibilities": ["EC2"],
  "containerDefinitions": [
    {
      "name": "n8n",
      "image": "${N8N_IMAGE}",
      "essential": true,
      "memoryReservation": 650,
      "portMappings": [{ "containerPort": 5678, "hostPort": 0, "protocol": "tcp" }],
      "environment": [
        { "name": "DB_TYPE", "value": "postgresdb" },
        { "name": "DB_POSTGRESDB_HOST", "value": "${RDS_ENDPOINT}" },
        { "name": "DB_POSTGRESDB_PORT", "value": "5432" },
        { "name": "DB_POSTGRESDB_DATABASE", "value": "n8n" },
        { "name": "DB_POSTGRESDB_USER", "value": "${DB_POSTGRESDB_USER}" },
        { "name": "DB_POSTGRESDB_PASSWORD", "value": "${DB_POSTGRESDB_PASSWORD}" },
        { "name": "DB_POSTGRESDB_SSL_REJECT_UNAUTHORIZED", "value": "false" },
        { "name": "N8N_ENCRYPTION_KEY", "value": "${N8N_ENCRYPTION_KEY}" },
        { "name": "N8N_HOST", "value": "${DOMAIN}" },
        { "name": "N8N_PORT", "value": "5678" },
        { "name": "N8N_PROTOCOL", "value": "https" },
        { "name": "N8N_WEBHOOK_URL", "value": "https://${DOMAIN}/" },
        { "name": "N8N_EDITOR_BASE_URL", "value": "https://${DOMAIN}/" },
        { "name": "N8N_PROXY_HOPS", "value": "1" },
        { "name": "GENERIC_TIMEZONE", "value": "America/Sao_Paulo" },
        { "name": "TZ", "value": "America/Sao_Paulo" },
        { "name": "N8N_ENFORCE_SETTINGS_FILE_PERMISSIONS", "value": "true" }
      ],
      "logConfiguration": {
        "logDriver": "awslogs",
        "options": {
          "awslogs-group": "/ecs/task-def-n8n",
          "awslogs-region": "us-east-2",
          "awslogs-stream-prefix": "n8n"
        }
      }
    }
  ]
}
```

Renderizar só as variáveis desejadas (não vaza outras do ambiente):
`envsubst '${N8N_IMAGE} ${RDS_ENDPOINT} ${DB_POSTGRESDB_USER} ${DB_POSTGRESDB_PASSWORD} ${N8N_ENCRYPTION_KEY} ${DOMAIN}' < task-def-n8n.json > /tmp/...`
(arquivo temporário no scratchpad, apagado depois).

## 7. Execução (etapas em ordem; confirmar com o usuário antes de cada etapa que cria recurso pago)

Convenção: `P="--profile n8n --region us-east-2"`.

### Etapa 1 — Preparação (sem custo)
- Login do profile `n8n`, descoberta de VPC/subnets/hosted zone/roles (seção 4).
- Adicionar `n8n/.env` ao `.gitignore`; criar `.env` (chmod 600) e `.env.example`.

### Etapa 2 — ACM (certificado wildcard)
- `aws acm request-certificate --domain-name "*.bcv.dev.br" --validation-method DNS $P`
- `aws acm describe-certificate` para obter o CNAME de validação → `aws route53 change-resource-record-sets` (UPSERT na hosted zone).
- `aws acm wait certificate-validated`.
- Obs.: o wildcard cobre `n8n.bcv.dev.br`, mas **não** o domínio raiz `bcv.dev.br`. Certificado ACM é regional: precisa estar em `us-east-2`.

### Etapa 3 — Security Groups (VPC default)
Descrições das inbound rules no formato obrigatório "acesso vindo de (sg)".

| SG | Inbound |
|---|---|
| `n8n-alb` | TCP **443** de `0.0.0.0/0` — "acesso publico HTTPS" (sem acento: o EC2 não aceita acentos em descrições de regra) |
| `n8n-ec2` | All TCP de `n8n-alb` — "acesso vindo de n8n-alb" (portas dinâmicas do ECS) |
| `n8n-db` | TCP 5432 de `n8n-ec2` — "acesso vindo de n8n-ec2" |

### Etapa 4 — RDS `n8n`
- DB subnet group (`n8n`) com as subnets de 2a e 2b (a AWS exige 2 AZs, mesmo sem Multi-AZ).
- `aws rds create-db-instance --db-instance-identifier n8n --db-instance-class db.t3.micro --engine postgres --engine-version <a confirmar> --allocated-storage 20 --backup-retention-period 0 --master-username $DB_POSTGRESDB_USER --master-user-password $DB_POSTGRESDB_PASSWORD --db-name n8n --vpc-security-group-ids <n8n-db> --db-subnet-group-name n8n --no-multi-az --no-publicly-accessible`
  (usuário e senha vêm do `.env` por variável de ambiente; **20 GB** e **sem backup automático**.)
- `aws rds wait db-instance-available`; capturar `Endpoint.Address` → `RDS_ENDPOINT`.
- A confirmar: versão do PostgreSQL oferecida pelo RDS e suportada pelo n8n (os manifests oficiais do n8n usam PG 18); comportamento de SSL (ver riscos).

### Etapa 5 — ECS: cluster, logs, launch template e Auto Scaling group (sem capacity provider)
- `aws ecs create-cluster --cluster-name cluster-n8n`
- `aws logs create-log-group --log-group-name /ecs/task-def-n8n` (+ retenção curta, ex. 7 dias).
- IAM: reutilizar `ecsInstanceRole` + instance profile se existirem; senão criar (policy `AmazonEC2ContainerServiceforEC2Role`).
- AMI (ECS-optimized **Amazon Linux 2023**, x86_64, a mais recente recomendada pela AWS no momento da execução):
  `AMI_ID=$(aws ssm get-parameter --name /aws/service/ecs/optimized-ami/amazon-linux-2023/recommended/image_id --query Parameter.Value --output text $P)`
  - O parâmetro `recommended` é atualizado pela AWS a cada nova release; por isso resolvo na hora e **registro o `AMI_ID` e o nome/data da imagem** (`aws ec2 describe-images --image-ids $AMI_ID`) na saída do script.
  - Não usar a variante `arm64` (t3.micro é x86_64) nem a AMI do Amazon Linux 2 (legado).
  - A confirmar na execução: que o caminho do parâmetro SSM existe e retorna uma AMI `available` em `us-east-2`.
- **Não** lançar a EC2 avulsa com `run-instances` (versão inicial, já substituída). Boas práticas aplicadas (ECS Developer Guide / ajuda do AWS CLI):
  1. **Launch template** `lt-n8n` (`aws ec2 create-launch-template`), não launch configuration. A AMI vai como `resolve:ssm:/aws/service/ecs/optimized-ami/amazon-linux-2023/recommended/image_id`, então toda instância nova nasce com a ECS-optimized AL2023 mais recente recomendada (vale também para `instance refresh`). Demais itens do template na seção 3 (IMDSv2, gp3 criptografado, IP público, SG, instance profile, user data). O IP público é necessário porque não há NAT: a instância precisa falar com o ECS e baixar a imagem do Docker Hub.
  2. **Auto Scaling group** `asg-n8n` (`aws autoscaling create-auto-scaling-group`) com `--launch-template LaunchTemplateName=lt-n8n,Version=$Latest`, `--min-size 1 --max-size 1 --desired-capacity 1`, `--vpc-zone-identifier <2a>,<2b>`, `--health-check-type EC2` (sem `--new-instances-protected-from-scale-in`) e tag `Name=n8n-ec2` com `PropagateAtLaunch`.
  3. **Sem capacity provider** (decisão): nada a criar nem associar ao cluster. A instância se registra sozinha pelo `ECS_CLUSTER=cluster-n8n` do user data. (Uma versão anterior usou o capacity provider `cp-n8n`, depois removido; ver seção 12.)
- Conferir: a instância do ASG registrada (`aws ecs list-container-instances --cluster cluster-n8n --filter "ec2InstanceId == <id>"`) com agente conectado e memória restante (~916 MiB).

### Etapa 6 — Task definition
- Renderizar o template (seção 6) e `aws ecs register-task-definition --cli-input-json file://...`.

### Etapa 7 — ALB e target group
- `aws elbv2 create-load-balancer --name n8n-alb --subnets <2a> <2b> --security-groups <n8n-alb> --scheme internet-facing --type application`
- `aws elbv2 create-target-group --name tg-n8n --protocol HTTP --port 5678 --target-type instance --vpc-id <default> --health-check-path /healthz --matcher HttpCode=200`
- `aws elbv2 create-listener --protocol HTTPS --port 443 --certificates CertificateArn=<wildcard> --ssl-policy <política TLS 1.2/1.3 vigente, a confirmar> --default-actions Type=forward,TargetGroupArn=<tg-n8n>`
- `aws elbv2 modify-target-group-attributes --target-group-arn <tg-n8n> --attributes Key=deregistration_delay.timeout_seconds,Value=30` (deregistration delay de 30 s em vez dos 300 s padrão: a task antiga é drenada mais rápido nos deploys).
- **Sem listener 80**: `http://n8n.bcv.dev.br` não responde (sem redirect). Consequência da decisão.

### Etapa 8 — Service
```
aws ecs create-service --cluster cluster-n8n --service-name service-n8n \
  --task-definition task-def-n8n --desired-count 1 --launch-type EC2 \
  --load-balancers targetGroupArn=<tg-n8n>,containerName=n8n,containerPort=5678 \
  --health-check-grace-period-seconds 120 \
  --deployment-configuration minimumHealthyPercent=0,maximumPercent=100 \
  --availability-zone-rebalancing DISABLED
```
- Usa `--launch-type EC2`, sem capacity provider strategy. Lição aprendida: um service criado **com** capacity provider (sem launch type) não consegue voltar ao launch type por `update-service` (erro "No launch type to fall back to for empty capacity provider strategy. Your service was not created with a launch type."), e passar strategy vazia faz o service herdar a default strategy do cluster. Para trocar é preciso **apagar e recriar** o service; antes de desassociar um capacity provider do cluster, nenhuma task/service pode usá-lo.
- **Rebalanceamento de AZ desativado** (`DISABLED` explícito) e deploy **0/100**. Para forçar um novo deploy com essas configurações: `./criar-infra.sh redeploy` (`update-service ... --force-new-deployment`).
- Grace period: o n8n roda migrations no primeiro start e a t3.micro é lenta.
- `minimumHealthyPercent=0` / `maximumPercent=100`: não cabem duas tasks de 650 MiB na instância, então o deploy para a antiga antes de subir a nova (indisponibilidade curta a cada atualização).

### Etapa 9 — Route 53
- UPSERT de registro **A alias** `n8n.bcv.dev.br` → `n8n-alb` (usar `DNSName` e `CanonicalHostedZoneId` de `aws elbv2 describe-load-balancers`; `EvaluateTargetHealth=false`).

### Etapa 10 — Validação
1. `aws elbv2 describe-target-health` → target `healthy`.
2. `curl -I https://n8n.bcv.dev.br/healthz` → 200.
3. Abrir `https://n8n.bcv.dev.br`, criar o usuário owner.
4. Criar workflow com Webhook e chamar a URL de produção (`https://n8n.bcv.dev.br/webhook/...`).
5. `aws ecs update-service --force-new-deployment` e confirmar que as credenciais salvas continuam funcionando (valida `N8N_ENCRYPTION_KEY` + RDS).
6. Logs: CloudWatch `/ecs/task-def-n8n`.

### Etapa 11 — Teardown (`destruir-infra.sh`, ordem inversa)
service (`delete-service --force`) → ALB (listener, TG) → **ASG `asg-n8n`** (`delete-auto-scaling-group --force-delete`, que termina a instância; conferir que a EC2 foi terminada) → **launch template `lt-n8n`** → cluster → RDS (`--skip-final-snapshot`, pois não há backup por decisão; os dados são perdidos) → SGs → registros Route 53 → certificado ACM → log group.
ALB, RDS e EC2 geram custo contínuo: derrubar quando não estiver em uso.

## 8. Variáveis do n8n (fonte: documentação oficial, via Context7)

- Banco: `DB_TYPE=postgresdb`, `DB_POSTGRESDB_HOST/PORT/DATABASE/USER/PASSWORD/SCHEMA`; SSL: `DB_POSTGRESDB_SSL_*`.
- Atrás de proxy/ALB: `N8N_HOST`, `N8N_PORT`, `N8N_PROTOCOL`, `N8N_PROXY_HOPS=1`, `N8N_EDITOR_BASE_URL`; o ALB já envia `X-Forwarded-For/Host/Proto`.
- Webhooks: `N8N_WEBHOOK_URL` (disponível desde 2.30.0; substitui `WEBHOOK_URL`, deprecada desde 2.35.0). A versão 2.48.8 atende.
- Criptografia de credenciais: `N8N_ENCRYPTION_KEY` (sem ela o n8n gera chave aleatória no primeiro start).
- Fuso: `GENERIC_TIMEZONE` e `TZ`. Health check: `/healthz`.

## 9. Riscos e itens a confirmar na implementação

| Risco / pendência | Mitigação |
|---|---|
| ~~Senha do BD e chave de criptografia em texto claro na task definition~~ (resolvido em 2026-12-13) | Agora ficam no **SSM Parameter Store** (`/n8n/DB_POSTGRESDB_PASSWORD`, `/n8n/N8N_ENCRYPTION_KEY`), referenciados por `secrets` nas task defs; o valor continua vindo do `.env`. Ver `n8n-queue-mode.md` (decisões) e `iam/README.md`. As revisões antigas (texto claro) são apagadas pelo `reaplicar` |
| RDS PostgreSQL recente pode exigir SSL (`rds.force_ssl`) e o n8n falhar ao conectar | Já incluído `DB_POSTGRESDB_SSL_REJECT_UNAUTHORIZED=false`; plano B: parameter group com `rds.force_ssl=0`. Validar no 1º start |
| Soft limit sem hard limit: vazamento afeta a instância | Monitorar; adicionar `memory` (hard) > 650 se necessário |
| t3.micro (1 GiB) apertada para uso pesado | Aceito; escalar a instância se necessário |
| Limite de pulls anônimos do Docker Hub | Uma instância costuma bastar; plano B: espelhar no ECR |
| Versão da imagem pode mudar | Tag fixa `2.48.8`; reavaliar `stable` antes do deploy; opcional: scan de vulnerabilidades |
| RDS **sem backup** (retention 0): sem restauração nem point-in-time; apagar ou perder o RDS = perder workflows e credenciais salvas | Decisão consciente; exportar workflows importantes pelo editor do n8n (JSON) se quiser guardá-los. Guardar a `N8N_ENCRYPTION_KEY` do `.env` fora do git |
| Sem listener 80 | `http://` não responde; usar sempre `https://` |
| Deploy com indisponibilidade curta (min healthy 0%) | Aceito (instância única) |
| Sem NAT: EC2 depende de IP público da subnet default | O launch template já pede `AssociatePublicIpAddress=true`; conferir `MapPublicIpOnLaunch` |
| ASG com max=1: se a instância falhar, o ASG a substitui, mas há indisponibilidade até a nova registrar e o n8n subir (~3 min); com instância em 2a ou 2b, o RDS single-AZ pode ficar em outra zona (tráfego entre AZs) | Aceito (single mode). Subir `max-size` só se quiser overlap em deploys, o que exigiria também reavaliar `minimumHealthyPercent` |
| Sem capacity provider não há managed draining: se o ASG substituir a instância, a task é interrompida sem drenagem graciosa e o n8n volta só quando a nova instância registrar e a task subir | Aceito (instância única, `max-size 1`); o ALB tira o target pelo health check |
| Rebalanceamento de AZ: o padrão de `create-service` é `ENABLED` | Sempre passar `--availability-zone-rebalancing DISABLED` (create e update) |
| Domínio `docs.aws.amazon.com` bloqueado no fetch do ambiente | Parâmetros ECS conferidos via `aws ... help` local |
| Detalhes AWS (política TLS do listener, versão PG, atributos RDS) | Confirmar em doc oficial/`aws ... help` antes de cada comando |

## 10. Referências

- n8n — Docker, PostgreSQL, reverse proxy, variáveis de ambiente: https://docs.n8n.io/hosting/ (índice) e páginas em `docs.n8n.io/deploy/host-n8n/...`
- n8n — Deploy to AWS (guia EKS, usado só como insumo conceitual): `docs.n8n.io/deploy/host-n8n/install-options/use-a-cloud-provider/deploy-to-aws`
- Regras do projeto: `.claude/rules/infraestrutura.md` (nomenclatura, SGs, simplicidade).

## 11. Checklist

- [x] Profile `n8n` criado e logado (conta correta, hosted zone `bcv.dev.br` presente)
- [x] `n8n/.env` no `.gitignore`; `.env` e `.env.example` criados
- [x] ACM wildcard emitido e validado
- [x] SGs `n8n-alb`, `n8n-ec2`, `n8n-db`
- [x] RDS `n8n` disponível (20 GB, sem backup)
- [x] Cluster `cluster-n8n` e log group `/ecs/task-def-n8n`
- [x] Launch template `lt-n8n` + ASG `asg-n8n` (EC2 `n8n-ec2` criada pelo ASG, AMI ECS-optimized AL2023 mais recente), **sem capacity provider**
- [x] `service-n8n` com launch type EC2, deploy 0/100, `availability-zone-rebalancing DISABLED`, novo deploy forçado
- [x] Target group `tg-n8n` com deregistration delay de 30 s
- [x] `task-def-n8n` registrada (`memoryReservation` 650, sem `memory`/`cpu` de task)
- [x] `n8n-alb` + `tg-n8n` + listener 443
- [x] `service-n8n` estável
- [x] Alias Route 53 `n8n.bcv.dev.br`
- [ ] Validação completa (healthz, owner, webhook, restart)
- [ ] `destruir-infra.sh` testado/documentado

## 12. Status da execução (handoff)

### ESTADO ATUAL: LIGADO (2026-12-03), aguardando a etapa 10 no navegador

Retomado em 2026-12-03 com `./criar-infra.sh ligar` (primeira execução real da função; funcionou sem ajustes, ~5 min). Estado: RDS `available`, ALB `n8n-alb` (novo DNS) com listener 443, alias `n8n.bcv.dev.br` recriado, ASG 1/1/1 (nova EC2 `i-03350ea4de507e3d4`), `service-n8n` com 1 task (launch type EC2, deploy 0/100, AZ rebalancing `DISABLED`), target `healthy`, `/healthz` = 200 e TLS válido. **O usuário owner do n8n ainda não foi criado: o primeiro a acessar `https://n8n.bcv.dev.br` vira o owner.**

**Lição (aconteceu de verdade):** o RDS parado **reiniciou sozinho** em 2026-12-03 02:05 UTC (evento da AWS: "being started due to it exceeding the maximum allowed time being stopped"), 8 dias depois de parado, e voltou a cobrar até este `ligar`. Ao deixar desligado por mais de 7 dias, o `desligar` precisa ser repetido a cada ~6 dias, ou o RDS deve ser removido (snapshot + apagar) se a pausa for longa.

**Ao terminar a etapa 10:** `./criar-infra.sh desligar` (e ver a regra de 7 dias acima).

### Histórico: estado desligado de 2026-11-25 a 2026-12-03

Executado `./criar-infra.sh desligar`. Verificado na AWS: nenhum ALB, nenhuma EC2, nenhum volume EBS, nenhum NAT/EIP.

| Recurso | Estado | Custo |
|---|---|---|
| RDS `n8n` | **parado** (`stopped`, 20 GB, dados e endpoint preservados) | só o armazenamento (~20 GB) |
| ALB `n8n-alb` + alias `n8n.bcv.dev.br` | **apagados** (ALB não pode ser parado; o alias foi removido para não ficar DNS apontando para o nada) | zero |
| EC2 / ASG `asg-n8n` | ASG mantido com min=0, desired=0, max=1; a EC2 foi terminada (é stateless; o estado do n8n está no RDS) | zero |
| `service-n8n` | mantido, desired=0, launch type EC2 | zero |
| Mantidos (gratuitos) | cluster `cluster-n8n`, `task-def-n8n:1`, `tg-n8n`, launch template `lt-n8n`, SGs `n8n-alb`/`n8n-ec2`/`n8n-db`, certificado ACM `*.bcv.dev.br` (e o CNAME de validação no Route 53), log group `/ecs/task-def-n8n`, `.env`, `.state` | zero (logs: centavos) |

**ATENÇÃO — RDS parado reinicia sozinho após 7 dias** (comportamento documentado em `aws rds stop-db-instance help`) e volta a cobrar. Se não for retomar em até 7 dias, rode `./criar-infra.sh desligar` de novo (ele para o RDS se estiver `available` e não faz mal o resto).

**Para retomar (1 comando):**
1. Se a sessão AWS expirou: `aws login --profile n8n` (no seu terminal).
2. `cd n8n && ./criar-infra.sh ligar`. Ordem executada: iniciar o RDS (espera `available`) → recriar ALB + listener 443 reaproveitando `tg-n8n`, SGs e certificado (etapa 7) → recriar o alias `n8n.bcv.dev.br` (etapa 9) → ASG 1/1/1 (nova EC2 pelo launch template) → esperar registrar no cluster → service desired 1 com novo deploy → conferir target `healthy`.
3. Tempo esperado: ~10 a 15 min. O **DNS do ALB muda** (novo ALB), por isso o alias é recriado; seu resolver local pode demorar a enxergar o nome (cache negativo).
4. Concluir a **etapa 10**: criar o owner em `https://n8n.bcv.dev.br`, workflow com webhook, restart da task (`./criar-infra.sh redeploy`). O usuário owner ainda **não** foi criado.
5. Ao terminar o dia: `./criar-infra.sh desligar`.

Itens já concluídos abaixo permanecem válidos (histórico).

**Concluído (etapas 1 a 4):** descobertas, certificado ACM `*.bcv.dev.br` (ISSUED), os 3 security groups e o **RDS `n8n`** (PostgreSQL 18.6, db.t3.micro, 20 GB gp2, sem backup, single-AZ, privado), criado em 2026-11-25 e **gerando custo desde então**.
Também concluídos em 2026-11-25: etapa 5 (cluster `cluster-n8n`, log group `/ecs/task-def-n8n` com retenção de 7 dias; a EC2 `n8n-ec2` foi criada primeiro avulsa e depois **migrada para launch template + ASG**, sem capacity provider; ver abaixo) e etapa 6 (`task-def-n8n:1`, `memoryReservation` 650, sem `memory`/`cpu` de task).
Também concluídos: etapa 7 (`n8n-alb` só com listener 443, política TLS `ELBSecurityPolicy-TLS13-1-2-2021-06`, `tg-n8n` com health `/healthz`), etapa 8 (`service-n8n`, 1 task, target `healthy`; o n8n 2.48.8 conectou no RDS sem ajuste de SSL e migrou o banco) e etapa 9 (alias `n8n.bcv.dev.br` → `n8n-alb`).
Validado pela AWS/curl: `/healthz` = 200 (`{"status":"ok"}`) via ALB com certificado `*.bcv.dev.br` válido; DNS resolve em 8.8.8.8, 1.1.1.1 e no NS autoritativo.
**Faltam: etapa 10 (validação no navegador: criar o usuário owner, workflow com webhook, restart da task) e o `destruir-infra.sh`.** O 1º acesso cria o owner: fazer logo, antes que outra pessoa o faça.
Avisos do log do n8n (não bloqueantes): runner Python interno indisponível (o runner JS funciona) e deprecações de `N8N_RUNNERS_MODE` etc.
Os IDs (VPC, subnets 2a/2b, hosted zone, AMI, ARN do certificado, SGs, endpoint do RDS, ALB, target group) estão em `n8n/.state` (ignorado pelo git).

**Ajustes de 2026-11-25 (noite):**
- **Target group:** `tg-n8n` com `deregistration_delay.timeout_seconds=30` (antes 300), já aplicado na AWS e na etapa 7 do script.
- **Auto Scaling:** o cluster **não** tinha ASG nem launch template (a EC2 tinha sido lançada com `run-instances`). Foi migrado para `lt-n8n` (versão 1) + `asg-n8n` (1/1/1, 2a e 2b, health check EC2). A EC2 avulsa `i-0d849260ef6fc89e4` foi desregistrada e terminada; a instância atual é a `i-0de06f1c5520fa9a9` (do ASG, IMDSv2 `required`, hop limit 2, mesma AMI ECS-optimized AL2023).
- **Capacity provider: usado e depois removido (decisão do usuário: ASG + launch type EC2).** Primeiro foi criado o `cp-n8n` e o service foi apagado/recriado com capacity provider strategy (EC2 launch type → ASG capacity provider não é transição válida de `update-service`). Em seguida o usuário preferiu o desenho simples; sequência que funcionou: limpar a default strategy do cluster (mantendo o provider associado) → apagar o service → recriar com `--launch-type EC2` → desassociar do cluster (`put-cluster-capacity-providers` com listas vazias) → `delete-capacity-provider cp-n8n` (agora `INACTIVE`) → tirar a scale-in protection do ASG e da instância → remover a tag `AmazonECSManaged` do ASG. Tentativas que **falharam** e por quê: strategy vazia no `update-service` (erro "No launch type to fall back to...", pois o service nasceu sem launch type) e desassociar o provider com o service ainda usando-o (`ResourceInUseException`).
- **Service:** launch type EC2, deploy 0/100 `ROLLING`, `availability-zone-rebalancing DISABLED` explícito, novo deploy forçado (`./criar-infra.sh redeploy`). Verificado: 1 task, target `healthy`, `/healthz` = 200, cluster sem capacity providers, ASG sem policies de scaling e sem tags do ECS, banco intacto (o n8n reinicia sem refazer migrations). Cada reinício custa ~1 min de indisponibilidade.
- `criar-infra.sh`: etapas 5b (`5b-asg`, sem capacity provider), 7 e 8 refletem o desenho final; funções de uso único `remover-cp` (já executada) e `redeploy` (reutilizável).

**Como retomar:** `cd n8n && ./criar-infra.sh <etapa>` (o script tem as etapas 1 a 9, `remover-cp`, `redeploy`, **`desligar`**, **`ligar`** e `diag`; o `destruir-infra.sh` ainda não existe). Rodar sempre com `bash` (o zsh não separa `$P` em argumentos).

**Pendências para continuar:**
1. **Etapa 10:** validação no navegador (criar o owner, workflow com webhook, restart da task). Ver acima.
2. **`destruir-infra.sh`** conforme a ordem da etapa 11 (service → ALB/TG → ASG com `--force-delete` → launch template → cluster → RDS → SGs → Route 53 → ACM → log group).
3. Opcional: remover do usuário `n8n` a política inline de `PassRole` (o launch template já foi criado; o ASG usa o service-linked role do Auto Scaling) quando não for mais criar templates/instâncias. Fica a decidir: ela ainda é necessária para atualizar o launch template com o instance profile.
4. Histórico de IAM: o `ecsInstanceRole` e o instance profile já existiam; a `IAMFullAccess` nunca foi anexada.

**Estado do git:** `.gitignore` modificado e `n8n/` ainda sem commit (o `.env` e o `.state` estão ignorados).
