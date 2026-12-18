# IAM dos segredos no SSM Parameter Store (n8n)

`DB_POSTGRESDB_PASSWORD` e `N8N_ENCRYPTION_KEY` ficam no SSM Parameter Store (SecureString, chave padrão `aws/ssm`)
em `/n8n/DB_POSTGRESDB_PASSWORD` e `/n8n/N8N_ENCRYPTION_KEY`. As task definitions só guardam o ARN (`secrets`).
Estes arquivos não contêm segredo nenhum. O usuário `n8n` não tem permissão de IAM, então os 2 comandos abaixo
são **únicos** e devem ser rodados por quem tem IAM (use um perfil administrador, não o `n8n`).

## 1. Permitir que o task execution role leia os parâmetros

```bash
aws iam put-role-policy --role-name ecsTaskExecutionRole --policy-name n8n-ssm-parameters \
  --policy-document file://iam/ecsTaskExecutionRole-ssm.json --profile <perfil-admin>
```

- Só `ssm:GetParameters` em `/n8n/*`. Não precisa de `kms:Decrypt` porque a chave é a padrão (`aws/ssm`).
- Conferir que a trust policy do role confia em `ecs-tasks.amazonaws.com` (é o padrão do `ecsTaskExecutionRole`).

## 2. Permitir que o usuário `n8n` grave os parâmetros e passe o role ao ECS

```bash
aws iam put-user-policy --user-name n8n --policy-name n8n-ssm-secrets \
  --policy-document file://iam/usuario-n8n-ssm.json --profile <perfil-admin>
```

- `ssm:PutParameter` / `ssm:DeleteParameter` só em `/n8n/*` (a leitura já vem de `AmazonSSMReadOnlyAccess`).
- `iam:PassRole` só do `ecsTaskExecutionRole`, só para `ecs-tasks.amazonaws.com` (necessário para registrar a
  task definition com `executionRoleArn`; se já existir uma política inline de `PassRole`, esta pode ser mesclada).
- Depois de publicados os parâmetros, o `ssm:PutParameter` só é necessário para **rotacionar** (`./criar-infra.sh ssm-secrets forcar`).

## Uso

```bash
cd n8n
./criar-infra.sh ssm-secrets      # publica no SSM o que ainda não existe (valores vêm do .env, nunca impressos)
./criar-infra.sh reaplicar        # ambiente ligado: nova revisão das task defs + novo deploy + apaga revisões antigas
./criar-infra.sh ssm-secrets forcar   # rotação: sobrescreve com o valor atual do .env (depois, reaplicar)
```

O `ligar` já chama `ssm-secrets` primeiro (falha cedo, antes de criar qualquer recurso pago).
Se uma task não subir com `ResourceInitializationError ... unable to pull secrets`, falta a permissão do passo 1
ou o parâmetro não existe na região `us-east-2`.
