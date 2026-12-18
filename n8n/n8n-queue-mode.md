# Plano: n8n queue mode na AWS (ECS + EC2 + ALB + RDS + ElastiCache Valkey) — `n8n-queue-mode`

> Status: **EXECUTADO em 2026-12-13: `./criar-infra.sh ligar queue` subiu a infra sem erros (exit 0).** Falta a validação funcional (owner, webhook em worker, queda de worker) e testar `ligar single` / `desligar`. Ver seção 12.
> Região: `us-east-2` · Profile AWS CLI: `n8n` · Domínio: `n8n.bcv.dev.br`
> Evolução de `n8n-ha-single-mode.md` (mantido como histórico). Tudo que não for citado aqui **continua como está no plano single mode**
> (VPC default, ACM wildcard, Route 53, RDS `n8n`, cluster, ASG, regras de simplicidade de `.claude/rules/infraestrutura.md`).

## 1. Objetivo e escopo

Separar o n8n em **main** (editor, webhooks, triggers/schedulers; só enfileira execuções) e **workers** (executam os workflows),
com **Valkey (ElastiCache)** como fila, seguindo o diagrama da atividade (main + w1 + w2 + ElastiCache).

Fluxo oficial (docs.n8n.io, "Enable queue mode"): o main recebe webhook/timer, gera a execução e passa o ID para o Redis/Valkey;
o próximo worker livre pega o ID, lê o workflow no RDS, executa, grava o resultado no RDS e avisa o Redis; o Redis avisa o main.

Fora do escopo: multi-main (exige licença Enterprise), webhook processors dedicados, task runners externos (sidecar `n8nio/runners`),
S3 para dados binários, Multi-AZ/réplica/failover, backup do Valkey, Secrets Manager, `bia.bcv.dev.br`.
**Com 1 EC2 e RDS/Valkey single-AZ continua sem alta disponibilidade real**: o ganho é separar a carga do editor da carga de execução.

## 2. Arquitetura

```
USER ─► Route 53 (n8n.bcv.dev.br, alias) ─► ALB n8n-alb (só :443, cert ACM *.bcv.dev.br)
          regra host-header n8n.bcv.dev.br ─► tg-n8n-main (health: /healthz)   [default: 404 fixo]
                                                └─► service-n8n-main (1 task, webhook + scheduler)
EC2 t3.small n8n-ec2 (ASG asg-n8n 1/1/1, cluster-n8n) roda 3 containers n8n:
   service-n8n-main   (desired 1)  ──enfileira──┐
   service-n8n-worker (desired 2: w1, w2) ◄─────┤   ElastiCache Valkey "n8n-cache" (cache.t4g.micro, 1 nó)
                                                 │
   main e workers ──► RDS PostgreSQL "n8n" (db.t3.micro, single-AZ)
```

## 3. Decisões fechadas

| Item | Decisão |
|---|---|
| Fila | **ElastiCache com engine Valkey** (decisão do usuário). Replication group `n8n-cache`, cluster mode **desligado**, **1 nó**, sem réplica, sem Multi-AZ, sem failover, **sem snapshot** (`--snapshot-retention-limit 0`). Nó: **`cache.t4g.micro`** (menor família t4g, limite escolhido) |
| Criptografia em trânsito (TLS) do Valkey | **Habilitada** (decisão do usuário): `--transit-encryption-enabled` no replication group e **`QUEUE_BULL_REDIS_TLS=true`** no main e nos workers (variável oficial do n8n: "Enable TLS on Redis connections"; o template oficial ECS do n8n-hosting também exige essa variável quando o ElastiCache tem `TransitEncryptionEnabled`). **Sem senha AUTH** (acesso restrito pelo SG `n8n-cache`). Opcional: o guia Terraform do n8n liga TLS e AUTH juntos; para AUTH use `--auth-token` (só aceito com TLS ligado) + `QUEUE_BULL_REDIS_PASSWORD`, que viraria um segredo novo no `.env` |
| Instância EC2 | **t3.small (2 GiB)** no lugar da t3.micro (decisão do usuário; contraria a regra "EC2 t3.micro" de `infraestrutura.md`, exceção consciente para o queue mode). Mesma `n8n-ec2`, mesmo ASG `asg-n8n` (1/1/1): **main + 2 workers na mesma EC2** |
| Launch template | Nova **versão** do `lt-n8n` com `InstanceType=t3.small` (versão 1 continua t3.micro, do single). O ASG passa a usar **versão explícita** (não `$Latest`): o `ligar <modo>` escolhe a versão do tipo do modo e, se a EC2 atual for de outro tipo, a termina para o ASG recriar |
| Services | `service-n8n-main` (desired **1**, atrás do ALB) e `service-n8n-worker` (desired **2**, sem ALB). Nomes conforme o diagrama. O `service-n8n` do single **continua existindo** (desired 0 quando o modo ativo é queue) |
| Task definitions | `task-def-n8n-main` e `task-def-n8n-worker` (templates `task-def-n8n-main.json` e `task-def-n8n-worker.json`). `task-def-n8n` continua sendo a do single |
| Target groups | **Um por modo**: `tg-n8n` (single) e `tg-n8n-main` (queue). Evita depender de regra de associação de TG a mais de um service e permite trocar de modo sem apagar services |
| Escolha do modo | `./criar-infra.sh ligar <single ou queue>` (obrigatório) e `desligar` (**sem modo: desliga tudo que estiver ligado**). **Só um modo roda por vez** (mesma EC2, ASG, RDS e domínio). `ligar` para o outro modo antes de subir o escolhido; o modo ativo fica em `MODO_ATIVO` no `.state` |
| Imagem | **Mesma tag exata** no main e nos workers (`n8nio/n8n:2.48.8`, reavaliar `stable` antes). Versões diferentes entre main e worker não são suportadas |
| Worker | Container com `command: ["worker", "--concurrency=5"]` (a doc recomenda concorrência >= 5 para não esgotar o pool do RDS; padrão é 10), **sem `portMappings`**, sem target group |
| Task runners | Mantém o modo **`internal`** (padrão, como no single mode). A doc o marca como deprecated/não recomendado em produção; risco aceito. Alternativa futura: sidecar `n8nio/runners` **por worker** |
| Execuções manuais | `OFFLOAD_MANUAL_EXECUTIONS_TO_WORKERS=true` no main (senão rodam no main e pesam na memória) |
| Dados binários | Padrão do queue mode (`database`): sem volume compartilhado e sem S3. Arquivos grandes ocupam o RDS (20 GB) |
| Pruning | `EXECUTIONS_DATA_PRUNE=true`, `EXECUTIONS_DATA_MAX_AGE=168` (7 dias) para proteger os 20 GB do RDS |
| Deploy do main | `minimumHealthyPercent=0` / `maximumPercent=100`, `--availability-zone-rebalancing DISABLED`, `--launch-type EC2` (igual ao single mode). **Nunca 2 mains** (duplicaria triggers; multi-main é Enterprise) |
| Deploy do worker | `minimumHealthyPercent=50` / `maximumPercent=100`, desired 2: troca um worker por vez, sem estourar a memória. Também `--launch-type EC2` e `DISABLED` |
| ALB | Mantém só listener 443. **Nova regra host-header `n8n.bcv.dev.br` → `tg-n8n`** (prioridade 1) e **ação padrão do listener = resposta fixa 404**, conforme o diagrama. `bia.bcv.dev.br` continua fora do escopo |
| Logs | Mesmo log group `/ecs/task-def-n8n`, prefixos `main` e `worker` (mantém o log group existente e a retenção de 7 dias) |
| Banco de dados | **Reaproveita o RDS `n8n` já existente** (mesmo banco, mesmo usuário master, mesmo SG `n8n-db`). Nenhum RDS, banco ou schema novo. O `ligar` só o inicia (e aborta se ele não existir, em vez de criar outro); a mesma tag de imagem (2.48.8) já migrou o banco no single mode, então main e workers não disputam migrations |
| Segredos | **`DB_POSTGRESDB_PASSWORD` e `N8N_ENCRYPTION_KEY` no SSM Parameter Store** (SecureString, chave padrão `aws/ssm`), em `/n8n/DB_POSTGRESDB_PASSWORD` e `/n8n/N8N_ENCRYPTION_KEY`, **iguais no main e nos workers**. As task defs só têm o ARN (`secrets` + `valueFrom`), nunca o valor. O ECS injeta na subida do container usando o **task execution role** `ecsTaskExecutionRole` (já existe na conta), que ganha `ssm:GetParameters` em `/n8n/*` (sem `kms:Decrypt`: a chave é a padrão). A fonte dos valores continua sendo o `n8n/.env` (nunca versionado); o `criar-infra.sh` os publica no SSM sem imprimi-los. O restante (`DB_POSTGRESDB_USER`, host, etc.) continua como variável comum, pois não é segredo. Isto é Parameter Store, **não** Secrets Manager (que segue fora do escopo). Vale também para o modo single. O TLS do Valkey não exige segredo novo (só AUTH exigiria) |

## 4. Capacidade de memória (ATENÇÃO)

A t3.small tem 2 GiB. Sobra para o ECS algo em torno de **~1,9 GiB** (na t3.micro eram 916 MiB de 1 GiB; **confirmar com `describe-container-instances`**, campo `remainingResources`).

| Container | `memoryReservation` (soft, MiB) |
|---|---|
| main | 512 |
| worker (x2) | 512 cada |
| **Total reservado** | **1536** (sobra ~400 MiB de folga) |

- Só `memoryReservation`, **sem `memory` hard** e sem `cpu`/`memory` no nível da task (mesma regra do single mode).
- Sem hard limit, um worker pode consumir mais que 512 e afetar os outros containers e o agente ECS. É o ponto mais frágil do desenho: 3 processos n8n (cada worker ainda com o runner de Code como processo filho) em 2 GiB.
- Se aparecerem OOM, tasks reiniciando ou service preso em `PENDING`: subir para **t3.medium** (nova versão do `lt-n8n`) antes de mexer em limites.
- t3 é *burstable*: 3 processos podem esgotar os créditos de CPU; acompanhar `CPUCreditBalance` no CloudWatch.

## 5. Valkey (ElastiCache)

- **Compatibilidade:** a doc do n8n só cita Redis. O BullMQ (a biblioteca de fila usada pelo n8n) documenta suporte a **Valkey** e a ElastiCache, com Redis/Valkey 6.2 ou superior (mínimo 5.0). Ou seja, é suportado pela camada de fila, mas **não é citado na doc do n8n**: validar na prática (etapa de validação, seção 8) e manter plano B com `--engine redis`.
- **Política de memória:** o BullMQ exige `maxmemory-policy=noeviction` (única que garante o funcionamento correto das filas). Criar **parameter group** `n8n-cache` com esse valor e passá-lo no create. Confirmado em `us-east-2`: o padrão dos parameter groups de Valkey é `maxmemory-policy=volatile-lru` (modificável), então o grupo dedicado é obrigatório. Versões de Valkey oferecidas: 7.2, 8.0, 8.1, 8.2, 9.0 e 9.1. **Escolha: Valkey 8.2** (family `valkey8`; BullMQ pede 6.2 ou superior), evitando a série 9.x por ser a mais nova. `cache.t4g.micro` está disponível para Valkey.
- **Rede:** subnet group `n8n-cache` (subnets 2a e 2b); SG novo `n8n-cache` (tabela abaixo). Sem acesso público.
- **Persistência:** sem snapshot. Se o Valkey perder os jobs, o n8n **não** reconstrói a fila a partir do Postgres: marca as execuções afetadas como *crashed* (doc "Production requirements"). Aceito.
- **O ElastiCache não pode ser parado** (como o RDS pode): para economizar, `desligar` **apaga** e `ligar` **recria** (~5 a 10 min) e o **endpoint muda a cada recriação**. Por isso as duas task definitions são **renderizadas e registradas de novo** no `ligar` (o RDS tem endpoint estável; o Valkey não).
- Custo: cobrado por hora enquanto existir; não há como "pausar".

## 6. Security Groups (VPC default)

Novo SG e ajuste de descrições no formato "acesso vindo de (sg)" (sem acento).

| SG | Inbound |
|---|---|
| `n8n-alb` | (sem mudança) TCP 443 de `0.0.0.0/0` |
| `n8n-ec2` | (sem mudança) All TCP de `n8n-alb`. Os workers não recebem tráfego do ALB |
| `n8n-db` | (sem mudança) TCP 5432 de `n8n-ec2`. Main e workers saem pela mesma EC2 |
| **`n8n-cache`** (novo) | TCP **6379** de `n8n-ec2` — "acesso vindo de n8n-ec2" |

## 7. Task definitions

Templates `task-def-n8n-main.json` e `task-def-n8n-worker.json` (renderizados por `envsubst` só com variáveis não secretas: imagem, endpoints, usuário, domínio, conta e ARN do role; o arquivo renderizado não contém mais segredo e nunca é versionado).
Base = `task-def-n8n.json` do single mode (bridge, `requiresCompatibilities: ["EC2"]`, imagem `${N8N_IMAGE}`, `awslogs`, mesmas variáveis de BD).

**Variáveis comuns (main e worker):**

| Variável | Valor |
|---|---|
| `EXECUTIONS_MODE` | `queue` |
| `QUEUE_BULL_REDIS_HOST` | `${REDIS_ENDPOINT}` (endpoint primário do replication group) |
| `QUEUE_BULL_REDIS_PORT` | `6379` |
| `QUEUE_BULL_REDIS_TLS` | `true` (obrigatório porque o Valkey tem criptografia em trânsito) |
| `DB_*` (exceto a senha) | iguais ao single mode (host `${RDS_ENDPOINT}`, usuário, `DB_POSTGRESDB_SSL_REJECT_UNAUTHORIZED=false`) |
| `secrets` → `DB_POSTGRESDB_PASSWORD` | ARN `arn:aws:ssm:us-east-2:<conta>:parameter/n8n/DB_POSTGRESDB_PASSWORD` (não é mais `environment`) |
| `secrets` → `N8N_ENCRYPTION_KEY` | ARN `.../parameter/n8n/N8N_ENCRYPTION_KEY`; **o mesmo parâmetro no main e no worker** (sem a mesma chave os workers não leem as credenciais) |
| `executionRoleArn` | `ecsTaskExecutionRole` (nível da task definition) |
| `N8N_HOST`, `N8N_PROTOCOL`, `N8N_WEBHOOK_URL`, `N8N_EDITOR_BASE_URL`, `N8N_PROXY_HOPS`, `GENERIC_TIMEZONE`, `TZ` | iguais ao single mode (a doc manda manter as mesmas variáveis em main/worker) |
| `EXECUTIONS_DATA_PRUNE` / `EXECUTIONS_DATA_MAX_AGE` | `true` / `168` |

**Só no main:** `OFFLOAD_MANUAL_EXECUTIONS_TO_WORKERS=true`; `portMappings` 5678 com `hostPort: 0`; `memoryReservation: 512`; log prefix `main`.
**Só no worker:** `command: ["worker", "--concurrency=5"]`; **sem** `portMappings`; `memoryReservation: 512`; log prefix `worker`.
Health check do worker (`QUEUE_HEALTH_CHECK_ACTIVE=true`, `/healthz`) é opcional e fica fora do desenho inicial.
Desligamento: `N8N_GRACEFUL_SHUTDOWN_TIMEOUT` (30 s padrão) e `stopTimeout` do ECS ficam nos padrões; só ajustar se houver workflows longos sendo interrompidos.

Variáveis do `.env` (somente nomes): as mesmas do single mode; **não há variável nova**. O `.env.example` ganhou comentários (como gerar com `openssl rand -hex 32`). `REDIS_ENDPOINT` vem do `.state`, como o `RDS_ENDPOINT`.
- `N8N_ENCRYPTION_KEY`: já existe no `.env`; agora é publicada em `/n8n/N8N_ENCRYPTION_KEY` (SSM) e referenciada nas task defs, **igual no main e no worker** (mesmo parâmetro, um único valor). Para trocar: altere o `.env`, rode `./criar-infra.sh ssm-secrets forcar` e `./criar-infra.sh reaplicar` (o container só lê o valor na subida). Para usar uma chave nova, gere outra com `openssl rand -hex 32` e atualize o `.env` (só você edita esse arquivo). **A troca invalida credenciais já salvas no banco** (se o owner e as credenciais ainda não foram criados, não há perda). Guarde a chave fora do git.

## 8. Execução (etapas; confirmar antes de cada etapa que cria recurso pago)

Convenção: `P="--profile n8n --region us-east-2"`. Rodar sempre com `bash`.

### Etapa 0 — Pré-requisitos (sem custo)
- **Segredos no SSM (único passo manual de IAM, por quem tem permissão de IAM; o usuário `n8n` não tem):** aplicar as duas políticas de `n8n/iam/` (ver `n8n/iam/README.md`): `ssm:GetParameters` em `/n8n/*` no `ecsTaskExecutionRole` e `ssm:PutParameter`/`DeleteParameter` em `/n8n/*` + `iam:PassRole` do `ecsTaskExecutionRole` no usuário `n8n`. Depois: `./criar-infra.sh ssm-secrets` (o `ligar` já o chama primeiro).
- `aws login --profile n8n`; `./criar-infra.sh diag`; levantar o que existe na AWS (estado ligado ou desligado) e o que falta.
- Anexar ao usuário `n8n` a política **`AmazonElastiCacheFullAccess`** (não estava na lista). O service-linked role do ElastiCache pode ser criado automaticamente na primeira criação; se faltar permissão, confirmar `iam:CreateServiceLinkedRole`.
- Se o ambiente single mode estiver ligado e o owner ainda não existir: criar o owner **ou** desligar antes (qualquer um que abrir a URL vira owner).

### Etapa 1 — Valkey
1. SG `n8n-cache` (6379 de `n8n-ec2`).
2. `aws elasticache create-cache-subnet-group` (`n8n-cache`, subnets 2a e 2b).
3. `create-cache-parameter-group --cache-parameter-group-family valkey8` + `modify-cache-parameter-group` com `maxmemory-policy=noeviction`.
4. `aws elasticache create-replication-group --replication-group-id n8n-cache --engine valkey --engine-version 8.2 --cache-node-type cache.t4g.micro --num-cache-clusters 1 --no-automatic-failover-enabled --no-multi-az-enabled --snapshot-retention-limit 0 --cache-subnet-group-name n8n-cache --security-group-ids <n8n-cache> --cache-parameter-group-name n8n-cache --transit-encryption-enabled`
   (a confirmar na hora: o `help` local ainda descreve as flags de criptografia só para `redis`; se o Valkey recusar, ajustar).
5. `aws elasticache wait replication-group-available`; capturar `NodeGroups[0].PrimaryEndpoint.Address` → `REDIS_ENDPOINT` no `.state`.

### Etapa 2 — EC2 t3.small
- `aws ec2 create-launch-template-version --source-version 1` do `lt-n8n` com `InstanceType=t3.small` e `update-auto-scaling-group` para a versão explícita; se o ASG tiver instância de outro tipo, zera o ASG e deixa o ASG recriar (feito por `asg_aplicar_tipo` no `ligar`).
- Conferir no cluster a memória restante (~1,9 GiB).

### Etapa 3 — Task definitions
- Renderizar e registrar `task-def-n8n-main` e `task-def-n8n-worker` (seção 7). Conferir `remainingResources` depois de subir as tasks.

### Etapa 4 — Services
1. O `service-n8n` do single **não é apagado**: o `ligar queue` só o deixa em desired 0 (sem queda por renomeação, e o TG do queue é outro).
2. `create-service service-n8n-main` (`--launch-type EC2`, `--desired-count 1`, `--load-balancers` para `tg-n8n-main`, `--health-check-grace-period-seconds 120`, deploy 0/100, `--availability-zone-rebalancing DISABLED`).
3. `create-service service-n8n-worker` (`--launch-type EC2`, `--desired-count 2`, **sem** load balancer, deploy min 50 / max 100, `--availability-zone-rebalancing DISABLED`).

### Etapa 5 — ALB
- `create-rule` no listener 443: condição `host-header = n8n.bcv.dev.br`, prioridade 1, forward para `tg-n8n-main`. No modo single o listener volta a ter só a ação padrão forward para `tg-n8n`, sem regras (função `alb_configurar_listener`, idempotente).
- `modify-listener`: ação padrão = `fixed-response` 404.
- Incluir as duas ações no passo de recriação do ALB do `ligar` (o ALB é recriado a cada `ligar`).

### Etapa 6 — Validação
1. `describe-target-health` = `healthy` e `curl -I https://n8n.bcv.dev.br/healthz` = 200; `curl -I -H 'Host: outro.exemplo' ...` direto no ALB = 404.
2. Logs do main mostram `queue`/Redis conectado; logs de cada worker mostram a conexão com o Redis e o *pickup* de jobs. **Valida o Valkey no BullMQ.**
3. Criar o owner, workflow com Webhook e Schedule: a execução aparece no log de um **worker**, e não do main.
4. Disparar várias execuções e confirmar que **w1 e w2** recebem jobs.
5. Parar uma task de worker (`stop-task`): o outro continua e o ECS repõe o parado. Credencial salva continua legível no worker (valida `N8N_ENCRYPTION_KEY`).
6. `./criar-infra.sh redeploy` (main) e novo deploy do worker: estabilidade e ausência de execuções *crashed*.

### Etapa 7 — Scripts
- `criar-infra.sh` **escrito** (ainda não executado na AWS; só validado com `bash -n` e render dos templates com valores fictícios). Comandos:
  - `ligar single|queue` (modo obrigatório): para o outro modo → RDS start → *(queue)* **Valkey (`q1-cache`) + re-render/registro das 2 task defs** → ALB + listener do modo + alias → ASG com o launch template do tipo do modo (1/1/1) → services do modo → conferir target `healthy`.
  - `desligar` (sem modo): desliga **tudo que estiver ligado, independente de ter subido por single ou queue**: todos os services do cluster (listados na AWS) a 0, ASG 0, alias, ALB (achado pelo nome), **Valkey apagado** (`delete-replication-group`, sem snapshot final; espera ficar `available` se ainda estiver criando) e RDS parado (espera `available` se estiver iniciando). Idempotente: pode rodar com qualquer parte já desligada.
  - `redeploy [modo]`, `diag [modo]` e `status` (mostra modo ativo, Valkey e os 3 services). Etapas avulsas com modo: `6-taskdef`, `7-alb`, `8-service` (padrão `single`) e `q1-cache`.
  - Lembrete: o RDS parado reinicia sozinho após 7 dias.
- `destruir-infra.sh` (ainda não existe), ordem inversa: services (main e worker) → ALB (regra, listener, TG) → ASG → launch template → **Valkey, subnet group, parameter group** → cluster → RDS → SGs (inclui `n8n-cache`) → Route 53 → ACM → log group.

## 9. Riscos e itens a confirmar

| Risco / pendência | Mitigação |
|---|---|
| 3 processos n8n em 2 GiB (soft limit, sem hard) | Medir `remainingResources` e uso real; plano B: t3.medium |
| Créditos de CPU da t3 esgotam | Acompanhar `CPUCreditBalance`; plano B: t3.medium ou modo `unlimited` |
| Valkey não citado na doc do n8n | BullMQ suporta; validar na etapa 6; plano B: engine `redis` |
| TLS: certificado do ElastiCache não aceito pelo cliente Redis do n8n (erro tipo `unable to verify the first certificate`) | O n8n só expõe `QUEUE_BULL_REDIS_TLS` (sem opção de CA/verificação na tabela oficial); o certificado é de uma CA da Amazon, normalmente confiada pelo Node. Validar nos logs na etapa 6; se falhar, plano B: Valkey sem TLS (`QUEUE_BULL_REDIS_TLS=false` e `--no-transit-encryption-enabled`), pois a criptografia em trânsito não pode ser ligada/desligada num replication group existente sem passar por modo `preferred` |
| `maxmemory-policy` padrão do ElastiCache diferente de `noeviction` | Parameter group dedicado (a confirmar o valor padrão e a family na execução) |
| Fila sem persistência/backup: perder o Valkey marca execuções como *crashed* | Aceito; workflows ficam no RDS |
| Endpoint do Valkey muda a cada recriação | `ligar` re-renderiza e re-registra as task defs |
| Valkey não pode ser parado | `desligar` apaga e `ligar` recria; custo contínuo enquanto existir |
| Mais conexões no RDS (main + 2 workers) | Concorrência 5 por worker; db.t3.micro comporta; conferir nos logs |
| Task runners `internal` (deprecated, mesmo UID do n8n) | Aceito, como no single mode; futuro: sidecar `n8nio/runners` por worker |
| Dados binários no RDS | Pruning de 7 dias; reavaliar S3 se houver arquivos grandes |
| Workers não saem pelo ALB: nenhum health check externo | Opcional: `QUEUE_HEALTH_CHECK_ACTIVE=true` + healthCheck de container |
| Usuário `n8n` sem permissão de ElastiCache | Anexar `AmazonElastiCacheFullAccess` (etapa 0) |
| Detalhes AWS (engine version, family, flags do Valkey) | Confirmar via `aws elasticache ... help`/`describe-*` antes de cada comando |

## 10. Referências

- n8n — Enable queue mode: `docs.n8n.io/deploy/host-n8n/configure-n8n/scaling/enable-queue-mode`
- n8n — Variáveis de ambiente do queue mode: `.../use-environment-variables/queue-mode`
- n8n — Production requirements (Redis): `docs.n8n.io/deploy/host-n8n/install-options/production-requirements`
- n8n — Task runners: `.../configure-n8n/set-up-task-runners` · Dados binários: `.../scaling/handle-binary-data` · Pruning: `.../scaling/manage-execution-data`
- BullMQ — Going to production (`maxmemory-policy`), datastores suportados (Valkey, ElastiCache)
- n8n-hosting (templates oficiais ECS Fargate com ElastiCache e workers) — apenas como insumo conceitual
- Plano anterior: `n8n-ha-single-mode.md`; regras: `.claude/rules/infraestrutura.md`

## 11. Checklist

- [x] Login do profile `n8n` (o create do ElastiCache funcionou sem ajuste de permissão)
- [x] Levantamento do que já existe na AWS (single desligado: RDS parado, sem ALB/EC2)
- [x] SG `n8n-cache`, subnet group, parameter group (`noeviction`)
- [x] Valkey `n8n-cache` disponível (`cache.t4g.micro`, TLS `required`, sem snapshot), endpoint no `.state`
- [x] `lt-n8n` versão 2 (`t3.small`) e instância nova no ASG
- [x] `task-def-n8n-main:1` e `task-def-n8n-worker:1` registradas
- [x] `service-n8n-main` (1) com target `healthy` e `service-n8n-worker` (2) estáveis
- [x] Regra host-header no ALB + ação padrão 404 (Host errado = 404)
- [ ] Validação: webhook executado em worker, w1 e w2 recebem jobs, queda de worker tolerada
- [x] `criar-infra.sh` com opção de modo no `ligar` (`single` ou `queue`), `desligar` sem modo (desliga tudo) e Valkey com TLS escrito (**falta testar na AWS**)
- [x] Templates `task-def-n8n-main.json` e `task-def-n8n-worker.json`
- [x] Templates das 3 task defs com `secrets` (SSM) + `executionRoleArn`; `ssm-secrets`, `reaplicar` e limpeza das revisões antigas no `criar-infra.sh` (**validados só localmente**)
- [x] Políticas IAM de `n8n/iam/` aplicadas (manual, console) e `./criar-infra.sh ssm-secrets` + `reaplicar` executados no ambiente ligado (2026-12-13)
- [ ] Teste real: `ligar single` (troca de modo) e `desligar`
- [ ] `destruir-infra.sh` escrito e documentado

## 12. Status da execução (2026-12-13)

**Subiu sem nenhum erro no script (nenhum ajuste foi necessário).** Estado: RDS `n8n` iniciado (existente), Valkey `n8n-cache` (TLS `required`, at-rest ligado, AUTH desligado), ALB `n8n-alb` com regra host-header e 404 padrão, alias `n8n.bcv.dev.br`, EC2 t3.small (lt-n8n v2), `service-n8n-main` 1/1 e `service-n8n-worker` 2/2, target `healthy`, `/healthz` = 200 com certificado válido, editor `GET /` = 200.
Memória da EC2: 1913 MiB registrados, **377 MiB livres** com as 3 tasks (reserva total 1536).
Logs: workers `ready` (concurrency 5, queue `jobs`), main com scheduler iniciado e "Cluster aligned on version 2.48.8".

**Pendências:**
1. **Criar o owner em `https://n8n.bcv.dev.br` logo** (o primeiro a acessar vira owner; o owner nunca foi criado).
2. Validação funcional: workflow com Webhook, execução aparece no log de um **worker**, w1 e w2 recebem jobs, `stop-task` de um worker.
3. Testar `./criar-infra.sh ligar single` (troca de modo) e `./criar-infra.sh desligar`.
4. `destruir-infra.sh` ainda não existe.
5. Ao terminar o dia: `./criar-infra.sh desligar` (apaga ALB e Valkey, para o RDS; lembrar da regra de 7 dias do RDS parado).

### Segredos no SSM Parameter Store (2026-12-13)

`/n8n/DB_POSTGRESDB_PASSWORD` e `/n8n/N8N_ENCRYPTION_KEY` gravados (SecureString, `alias/aws/ssm`, tier Standard, versão 1).
`reaplicar` executado com sucesso (exit 0): `task-def-n8n-main:2` e `task-def-n8n-worker:2` usam `secrets` + `executionRoleArn`
(0 segredos em `environment`, 2 em `secrets`); services estáveis, target `healthy`, webhook de produção respondeu 200 e a execução 15 passou pelo worker.
As revisões 1 de main e worker (texto claro) foram apagadas.
O single foi migrado para `task-def-n8n:2` (SSM) e a revisão 1 (texto claro) foi apagada; **o `service-n8n` (desired 0) ainda referencia a revisão 1, agora `DELETE_IN_PROGRESS`**,
porque o `update-service` falhou (o `tg-n8n` não tem ALB associado enquanto o listener aponta para o `tg-n8n-main`).
Isso se resolve sozinho no próximo `./criar-infra.sh ligar single`: o ALB/listener é configurado antes de `servicos_subir`, que aponta o service para a revisão 2.
Pendente: testar esse `ligar single` e confirmar que ele sobe com os segredos vindos do SSM.
