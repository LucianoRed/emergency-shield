# emergency-shield

Proxy reverso Apache para bloqueios emergenciais na frente de aplicacoes JBoss no OpenShift.

O `apache_shield.sh` coloca um Apache (`shield`) entre a Route e o Service da aplicacao,
sem alterar a aplicacao. O Apache:

- bloqueia endpoints administrativos (`jmx-console`, `web-console`, `admin-console`,
  `invoker`, `jmx-invoker-service`, `status`, `server-status`, `server-info`);
- bloqueia os metodos `TRACE`, `TRACK`, `CONNECT` e `DEBUG`;
- aceita somente HTTP/1.1 (`mod_http2` nao e carregado);
- repassa todo o resto para o backend original.

As regras ficam em [shield.conf](shield.conf).

## Build da imagem

A imagem tem que ser `linux/amd64`, que e a arquitetura dos nodes do cluster. Em Mac com
Apple Silicon (arm64) o build padrao gera uma imagem arm64, que nao roda no cluster, entao
informe a plataforma sempre.

Defina o nome da imagem (troque `<org>` e a tag):

```bash
export IMAGEM_APACHE_SHIELD=quay.io/<org>/emergency-shield:1.4
```

### Docker

```bash
docker login quay.io
docker buildx build --platform linux/amd64 --pull -t "$IMAGEM_APACHE_SHIELD" --push .
```

`--pull` garante que a imagem base mais recente seja usada. `--push` envia direto para o
registry. Se preferir testar localmente antes, troque `--push` por `--load` e depois rode
`docker push "$IMAGEM_APACHE_SHIELD"`.

### Podman

```bash
podman login quay.io
podman build --platform linux/amd64 --pull=always -t "$IMAGEM_APACHE_SHIELD" .
podman push "$IMAGEM_APACHE_SHIELD"
```

### Teste local (opcional)

```bash
docker run --rm -p 8080:8080 -e BACKEND_URL=http://host.docker.internal:8081 "$IMAGEM_APACHE_SHIELD"

curl -i localhost:8080/__shield_health   # 200 OK
curl -i localhost:8080/jmx-console       # 403 Blocked by Emergency Shield
```

Em Mac arm64 a imagem amd64 roda emulada, entao fica mais lenta, mas serve para o teste.

### Vulnerabilidades

O Dockerfile roda `dnf update` no build para aplicar as correcoes que ainda nao estao na
imagem base `ubi9/httpd-24`. Para pegar novas correcoes, basta rebuildar e publicar uma
nova tag. CVEs que continuarem aparecendo no Quay depois do rebuild ainda nao tem pacote
corrigido pela Red Hat.

Se o build falhar com `needs XMB more space on the / filesystem`, falta espaco no Docker:
limpe imagens antigas (`docker image prune -a`) ou aumente o disco do Docker Desktop.

## Uso do script

### Pre-requisitos

- `oc` logado no cluster, com permissao para criar Deployment/Service e alterar Routes no
  namespace;
- `jq`;
- a imagem publicada e acessivel pelo cluster (se o repositorio no Quay for privado, o
  namespace precisa de um pull secret).

```bash
export IMAGEM_APACHE_SHIELD=quay.io/<org>/emergency-shield:1.4
```

### Comandos

```bash
./apache_shield.sh ativar    <rota> [namespace]
./apache_shield.sh desativar <rota> [namespace]
./apache_shield.sh status    <rota> [namespace]
```

Sem `namespace`, o script usa o projeto atual (`oc project -q`). Se o arquivo nao estiver
executavel, rode `chmod +x apache_shield.sh` ou use `bash apache_shield.sh ...`.

### Ativar

```bash
./apache_shield.sh ativar minha-app meu-namespace
```

O script:

1. le a Route e descobre o Service e a porta do backend;
2. cria um Deployment e um Service `shield-<rota>-<hash>` com o Apache apontando para o
   backend;
3. espera o Apache ficar pronto (se nao ficar, para aqui e a Route continua intacta);
4. altera a Route para apontar para o Apache e guarda a configuracao original na annotation
   `emergency-shield/original-backend`.

O fluxo fica: `Route -> shield -> Service original`.

Limitacoes (o script recusa nesses casos):

- TLS `passthrough` ou `reencrypt` (so `edge` ou sem TLS);
- Routes com `alternateBackends`;
- Route que ja tem um shield ativo;
- Deployment ou Service do shield que ja existem de uma tentativa anterior: remova-os
  antes (`oc delete deployment,svc -l app=shield-...`).

### Status

```bash
./apache_shield.sh status minha-app meu-namespace
```

Mostra se o shield esta ativo, a configuracao original guardada e os pods do Apache.

### Desativar

```bash
./apache_shield.sh desativar minha-app meu-namespace
```

O script devolve a Route para o Service e a porta originais, espera 30 segundos para os
routers convergirem e depois remove o Deployment e o Service do Apache.

Se a Route tiver sido alterada por fora depois da ativacao, o script nao faz o rollback
automatico. Nesse caso, confira a annotation `emergency-shield/original-backend` e
restaure a Route manualmente.

### Variaveis opcionais

| Variavel                 | Padrao | Uso                                              |
|--------------------------|--------|--------------------------------------------------|
| `IMAGEM_APACHE_SHIELD`   | -      | Imagem do Apache (obrigatoria para `ativar`)     |
| `REPLICAS_APACHE_SHIELD` | `2`    | Replicas do Apache                               |
| `TIMEOUT_APACHE_SHIELD`  | `180s` | Tempo maximo de espera pelo rollout              |
| `SHIELD_DRAIN_SECONDS`   | `30`   | Espera entre restaurar a Route e remover o Apache |
| `CONFIGMAP_EXTRA_SHIELD` | -      | ConfigMap com bloqueios extras (ver abaixo)      |

### Bloqueios adicionais por ConfigMap

O `00-shield.conf` da imagem cobre console de middleware e metodos perigosos.
Regras novas entram por um ConfigMap, **sem rebuild da imagem**. Ele e montado
em `/etc/httpd/shield.d/` e **toda chave terminada em `.conf`** e incluida antes
do proxy reverso, em ordem alfabetica. Assim da para juntar regras genericas e
regras especificas da aplicacao no mesmo ConfigMap. Apagar o ConfigMap (e
recriar o shield) devolve o conjunto de regras original.

Os arquivos podem usar `mod_rewrite` (caminhos), `mod_headers` (cabecalhos) e
`mod_security` (parametros de query string e de corpo de POST, ja decodificados
como a aplicacao os ve). O mod_security ja vem carregado na imagem, sem CRS.

| Arquivo | Para que serve |
|---|---|
| [openshift/extra-block.conf](openshift/extra-block.conf) | Regras genericas: `actuator`, `WEB-INF`, `META-INF`, `manager`, `.git`, `.env`, backups (`*.bak`, `*.sql`, `*.zip`...), httpoxy |
| [openshift/exemplos/app-vulneravel.conf](openshift/exemplos/app-vulneravel.conf) | Exemplo de regras feitas a partir de um relatorio de pentest: SQL injection no login e na busca, command injection, path traversal, bypass de admin, `/icons/` e cabecalhos de seguranca |

Ajuste os arquivos para a aplicacao antes de aplicar: regra que pega caminho ou
parametro legitimo bloqueia funcionalidade.

```bash
oc create configmap emergency-shield-extra -n meu-namespace \
  --from-file=10-generico.conf=openshift/extra-block.conf \
  --from-file=20-app-vulneravel.conf=openshift/exemplos/app-vulneravel.conf

export IMAGEM_APACHE_SHIELD=quay.io/<org>/emergency-shield:1.4
export CONFIGMAP_EXTRA_SHIELD=emergency-shield-extra
./apache_shield.sh ativar minha-app meu-namespace
```

Conferir depois:

```bash
./apache_shield.sh status minha-app meu-namespace     # mostra o ConfigMap em uso
curl -i https://<rota>/actuator/env                     # 403 Blocked by Emergency Shield
curl -i "https://<rota>/?p=busca&q=%27"                 # 403 (exemplo app-vulneravel)
oc logs deploy/shield-minha-app-<hash> | grep ModSecurity   # qual regra bloqueou
```

Para mudar as regras sem recriar o shield, edite o ConfigMap e reinicie o
Deployment do Apache. O Apache so le a configuracao ao iniciar, e um erro de
sintaxe faz o pod novo nao ficar pronto (os antigos continuam atendendo):

```bash
oc edit configmap emergency-shield-extra -n meu-namespace
oc rollout restart deployment/shield-minha-app-<hash> -n meu-namespace
oc rollout status deployment/shield-minha-app-<hash> -n meu-namespace
```

Se o ConfigMap for informado e nao existir (ou nao tiver nenhuma chave `*.conf`
com conteudo), o `ativar` para antes de criar qualquer recurso.

#### Escrevendo regras novas

1. Parta do achado: caminho (`/actuator`, `/icons/`) ou parametro (`?host=`,
   campo de formulario).
2. Caminho: `RewriteRule "<regex>" - [F,L,NC]`. Termine a regex em
   `([/;]|$)` para pegar tambem `;x` e subcaminhos.
3. Parametro: `SecRule ARGS:/^\s*nome(?:\[.*)?$/ "!@rx ^<valores permitidos>$" "id:<id>,phase:2,t:none,deny,status:403,log,msg:'...'"`.
   Prefira lista do que e permitido a lista do que e proibido. Nao use `|`
   dentro da regex do alvo: o mod_security usa `|` para separar alvos.
4. Use IDs unicos entre todos os arquivos do ConfigMap (o exemplo usa
   10100-10199).
5. Teste localmente antes de aplicar, montando os arquivos no lugar do ConfigMap:

```bash
mkdir -p /tmp/shield.d && cp openshift/extra-block.conf /tmp/shield.d/10-generico.conf
docker run --rm -p 8080:8080 -e BACKEND_URL=http://host.docker.internal:8081 \
  -v /tmp/shield.d:/etc/httpd/shield.d:ro "$IMAGEM_APACHE_SHIELD"
curl -i http://localhost:8080/actuator/env    # 403
```

#### Gerando as regras com IA

O [openshift/exemplos/app-vulneravel.conf](openshift/exemplos/app-vulneravel.conf)
foi gerado assim: um assistente de IA (Claude, por exemplo) recebe o relatorio
de pentest e devolve o arquivo `.conf`. O prompt abaixo ja traz as restricoes do
shield e os erros que costumam aparecer. Copie, cole o relatorio no final e
revise o resultado antes de aplicar: a IA nao conhece o trafego legitimo da sua
aplicacao, e regra errada bloqueia usuario de verdade.

```text
Voce vai escrever regras de bloqueio de emergencia para o Emergency Shield, um
Apache 2.4.62 (UBI 9) usado como proxy reverso na frente de uma aplicacao
vulneravel no OpenShift. O objetivo e segurar a exploracao dos achados do
pentest abaixo ate o codigo ser corrigido, sem quebrar o uso normal da
aplicacao.

Ambiente:
- O arquivo sera montado por ConfigMap em /etc/httpd/shield.d/ e incluido
  antes do ProxyPass "/". Voce pode usar mod_rewrite, mod_headers e
  mod_security 2.9 (ja carregado, SecRuleEngine On, SecRequestBodyAccess On,
  sem CRS).
- A imagem ja bloqueia TRACE/TRACK/CONNECT/DEBUG, consoles JBoss
  (jmx-console, web-console, admin-console, invoker, status, server-status) e
  remove Server/X-Powered-By do backend. Nao repita isso.
- Bloqueio deve devolver 403 (o ErrorDocument da imagem cuida da mensagem).

Regras de escrita:
- Parametros (query string ou corpo de POST): use SecRule do mod_security,
  phase:2, porque ele decodifica nomes e valores como a aplicacao. Nao use
  mod_rewrite em QUERY_STRING para isso.
- Prefira lista do que e permitido (!@rx ^[...]$) a lista do que e proibido.
  Em valores que entram entre aspas no SQL, bloqueie aspa simples e barra
  invertida.
- Alvo por nome de parametro: ARGS:/^\s*nome(?:\[.*)?$/ (aceita "nome[]" e
  espacos, que PHP e outras linguagens normalizam). Nunca use "|" dentro da
  regex do alvo: o mod_security usa "|" para separar alvos.
- Caminhos: RewriteRule "<regex>" - [F,L,NC], terminando em ([/;]|$).
- IDs de regra unicos na faixa <escolha uma faixa, ex.: 10200-10299>.
- Comente cada bloco citando o achado que ele mitiga.

Entrega:
1. Um unico arquivo .conf, pronto para o ConfigMap.
2. Lista dos achados que NAO podem ser mitigados no proxy (ex.: IDOR,
   falha de autorizacao que depende da sessao) e o porque. Se fizer sentido,
   inclua uma regra comentada que desliga a funcionalidade afetada.
3. Comandos curl para testar: cada PoC do relatorio deve dar 403 e o uso
   normal de cada funcionalidade deve continuar 200.

Relatorio do pentest:

<inclua a analise do seu pentest aqui>
```

Com o arquivo gerado, siga o teste local do passo 5 acima e so depois crie o
ConfigMap.

#### Compatibilidade

- **Sem `CONFIGMAP_EXTRA_SHIELD`** o script funciona como antes: gera o mesmo
  Deployment da versao anterior, com qualquer imagem.
- **Com `CONFIGMAP_EXTRA_SHIELD`** e preciso a imagem 1.4 ou mais nova (que tem
  o `IncludeOptional /etc/httpd/shield.d/*.conf`). Com imagem antiga o pod
  subiria sem as regras; por isso o `ativar` confere no Apache, via
  `oc exec ... httpd -D DUMP_INCLUDES`, se cada chave foi carregada, e para
  sem trocar a Route se nao foi. O usuario precisa de permissao de `exec` no
  namespace.
- Um ConfigMap com uma unica chave `extra-block.conf` (formato da primeira
  versao deste recurso) continua valido.
