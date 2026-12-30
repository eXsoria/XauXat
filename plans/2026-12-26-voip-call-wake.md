# Canal de chamadas VoIP (call wake) — Plano de implementação

> Atualização do contrato (#308). O recetor cria sempre um `callUUID` local aleatório para o CallKit. O evento e `/_call get` expõem separadamente `wireCallUUID` opcional. Para associar o aviso ao convite, verificar também a conta, o contacto e a chave do aviso. Nunca usar o valor remoto sozinho como identidade nem como UUID do sistema. Esta regra substitui as instruções de reutilização abaixo.

> Alteração de privacidade (30/12/2026), antes de haver qualquer app a usar o serviço. Substitui o que estiver abaixo sobre `cap/add`, `cap/remove`, o corpo do push e os limites associados. O protocolo atual está em `server/call-wake/README.md`.
> - `POST /v1/caps` troca a lista inteira de chaves de toque. A lista tem sempre 64, 128, 256 ou 512 chaves, por ordem, e a app completa-a com chaves falsas.
> - Quem liga substitui a sua chave depois de a usar, no máximo uma vez por dia.
> - `register` leva também `push_key`. O serviço cifra o push para essa chave, e a Apple só vê um bloco de tamanho fixo.
> - Uma opção nas Definições desliga o toque. A app pede então ao serviço que esqueça o registo.

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Fazer o iPhone tocar de imediato numa chamada recebida, através de um push `voip` próprio, sem depender do arranque do Tor dentro da extensão de notificações.

**Architecture:** Um serviço pequeno (`xauxat-call-wake`) fica atrás de um onion v3 e guarda, por dispositivo, o token PushKit e uma lista de chaves públicas de toque, uma por contacto autorizado a ligar. Quem liga assina um pedido de toque com a chave privada desse contacto e envia-o por Tor; o serviço verifica a assinatura e envia um push `voip` cujo conteúdo é o próprio pedido assinado. O telefone de destino volta a verificar a assinatura, mostra a chamada no CallKit e só então arranca o Tor para ir buscar o convite real pelo caminho SMP que já existe. O caminho atual (NSE) mantém-se como reserva.

**Tech Stack:** Go (biblioteca-padrão + `go.etcd.io/bbolt`), Docker Compose, Tor onion v3, APNs HTTP/2 com token `.p8`; Haskell (núcleo `simplex-chat` deste fork); Swift (PushKit, CallKit, CryptoKit, Network).

**Spec:** não existe documento de especificação separado. Este plano parte de `server/ntf/README.md` (secção "Calls while Tor is unavailable"), de `apps/ios/spec/services/calls.md` e das decisões abaixo. Os executores leem os três.

## Decisões tomadas (rever antes de executar)

1. **Dois canais APNs, um serviço novo.** O `ntf` não muda. O serviço novo usa a mesma chave `.p8` e o tópico `pt.exsoria.xauxat.voip`.
2. **Autorização por contacto com Ed25519.** Quem liga gera o par de chaves e envia a pública ao contacto pelo canal cifrado. O contacto regista-a no serviço. A privada nunca sai do telefone de quem liga. O identificador público (`cap`) é derivado da chave, por isso não é preciso resposta.
3. **A troca da chave exige um evento novo no núcleo** (`x.call.ring.key`). Não há hoje nenhuma mensagem invisível entre contactos.
4. **O UUID da chamada passa a ser escolhido por quem liga.** Hoje o núcleo do destinatário gera um UUID aleatório ao receber o convite, o que impede o toque antecipado de coincidir com o convite real. O `CallId` (16 bytes) passa a ser esse UUID.
5. **O toque não mostra o nome do contacto.** O ecrã diz "XauXat call", como já acontece no caminho NSE.
6. **Ativo só com notificações em modo Instant, CallKit ligado e perfil principal.** O aviso de privacidade do modo Instant ganha um parágrafo. Sem isto, a app não regista o token e pede ao serviço que o esqueça.
7. **Perfil de disfarce:** ao entrar no perfil de disfarce a app pede ao serviço que esqueça o token. Se um toque chegar antes disso, a Apple obriga a mostrar uma chamada; a app mostra "XauXat call" e termina-a ao fim de 1 segundo. Ao voltar ao perfil principal a app regista-se de novo e reenvia as chaves.
8. **Fora de âmbito:** o canal SMP dedicado sem Tor (filas próprias para sinalização). Com este plano o telefone toca logo, mas atender continua a precisar de Tor no destinatário.

## Protocolo `xauxat-call-wake/v1`

HTTP/1.1 simples sobre o onion (o endereço onion autentica e cifra). Corpos JSON com no máximo 2048 bytes. Bytes em base64url sem `=`.

| Campo | Formato |
|---|---|
| `reg_key`, `ring_key` | chave pública Ed25519, 32 bytes, 43 caracteres |
| `reg`, `cap` | primeiros 16 bytes de SHA-256 da chave pública, 22 caracteres |
| `sig` | assinatura Ed25519, 64 bytes, 86 caracteres |
| `token` | token PushKit em hexadecimal minúsculo, 64 a 200 caracteres |
| `env` | `production` ou `sandbox` |
| `call` | UUID em minúsculas, 36 caracteres |
| `ts` | segundos Unix, inteiro |

Mensagens assinadas (UTF-8, campos separados por `\n`, sem `\n` final):

```text
xauxat-call-wake/v1/register\n{reg}\n{token}\n{env}\n{ts}
xauxat-call-wake/v1/cap-add\n{reg}\n{cap}\n{ring_key}\n{ts}
xauxat-call-wake/v1/cap-remove\n{reg}\n{cap}\n{ts}
xauxat-call-wake/v1/ring\n{cap}\n{call}\n{ts}
```

| Pedido | Corpo | Assina | Sucesso | Erros (`{"error":"<código>"}`) |
|---|---|---|---|---|
| `POST /v1/register` | `reg_key, token, env, ts, sig` | chave de registo | 201 se o registo foi criado, 204 se já existia com a mesma chave | 400 `invalid`, 400 `stale`, 403 `bad_signature`, 503 `full` (serviço cheio ou limite global de registos novos) |
| `POST /v1/forget` | `token` | ninguém (o token é o segredo) | 204 sempre | 400 `invalid` |
| `POST /v1/cap/add` | `reg, ring_key, ts, sig` | chave de registo | 204 | 404 `unknown_registration`, 409 `cap_limit`, 429 `rate_limited`, 400, 403 |
| `POST /v1/cap/remove` | `reg, cap, ts, sig` | chave de registo | 204 | 400, 403 |
| `POST /v1/ring` | `cap, call, ts, sig` | chave de toque | 202 | 404 `unknown_cap`, 403 `bad_signature`, 400 `stale`, 429 `rate_limited`, 502 `push_failed` |
| `GET /healthz` | — | — | 200 `ok` | — |

Valores fixos: tolerância de `ts` de 300 s nos pedidos de registo e de 120 s no toque; repetição do mesmo par (`cap`, `call`) em 300 s devolve 202 sem novo push; no máximo 3 toques por minuto e 30 por hora por `cap`; no máximo 512 `cap` por registo; no máximo 200 000 registos; um registo sem renovação expira ao fim de 45 dias; a app renova uma vez em cada arranque e ao fim de 7 dias. A resposta 201 diz à app que o serviço não tinha o registo e que todos os `cap` têm de ser reenviados. Registar um token que pertencia a outra chave substitui o registo anterior e apaga os `cap` dele.

Limites agregados, acrescentados durante a execução (a revisão da tarefa 5 mostrou que um chamador anónimo podia encher o serviço ou usar a chave APNs partilhada com o `ntf`): no máximo 20 registos novos por minuto e 300 por hora em todo o serviço (503 `full`); no máximo 10 pushes por minuto e 60 por hora por registo, e 60 por minuto e 1200 por hora em todo o serviço (429 `rate_limited`); no máximo 100 `cap/add` por minuto e 6000 por hora em todo o serviço (429 `rate_limited`; a app volta a tentar na passagem seguinte); renovar um registo igual com menos de 1 hora devolve 204 sem escrever. Um 202 no toque significa que um push dessa chamada foi entregue à Apple agora ou dentro da janela de 300 s: quando o push falha ou um limite agregado recusa, a entrada de repetição do `cap` é retirada. Os orçamentos por registo e globais não são devolvidos. Quando a Apple rejeita um token, o serviço esquece esse token (não o registo que entretanto tenha mudado de token). Outros caminhos e métodos devolvem 404 `not_found` e 405 `method_not_allowed`; corpos maiores devolvem 413 `too_large`; erros internos devolvem 500 `internal`.

Push enviado: `POST /3/device/{token}` com `apns-push-type: voip`, `apns-topic: pt.exsoria.xauxat.voip`, `apns-priority: 10`, `apns-expiration: ts + 60`. Corpo: `{"v":1,"cap":"…","call":"…","ts":…,"sig":"…"}`.

## Global Constraints

- O serviço nunca escreve em logs tokens, `reg`, `cap`, `call` nem corpos de pedidos. Só contadores e códigos de estado.
- O serviço escuta apenas em loopback dentro do VPS. A única entrada pública é o onion.
- A app só fala com o serviço pelo SOCKS do Tor embutido. Sem Tor pronto, não tenta por outra via.
- Com `XAUXAT_CALL_WAKE_ONION` vazio ou inválido a funcionalidade fica desligada e nada muda em relação a hoje. `Debug.xcconfig` fica vazio.
- Bundle ID `pt.exsoria.xauxat`; tópico VoIP `pt.exsoria.xauxat.voip`. O entrypoint recusa outro valor.
- Deployment target iOS 15.0. Não usar `ProxyConfiguration` (iOS 17).
- Cada push `voip` recebido tem de resultar em `reportNewIncomingCall` antes de chamar o `completion` do PushKit, em todos os ramos.
- O caminho NSE existente não pode regredir: os testes `scripts/ios/test-call-signaling.sh` e `scripts/ios/test-nse-tor.sh` continuam verdes.
- Texto novo visível ao utilizador existe em inglês e em português europeu, nos dois catálogos.
- Antes de escrever código contra `bbolt`, `net/http` (HTTP/2), PushKit, CallKit ou CryptoKit, consultar a documentação atual pelo Context7.
- A app iOS liga a um arquivo do núcleo compilado no CI. As tarefas 12 a 15 só compilam com o artefacto `XauXat-iOS-Native-Core-<sha>` de um commit que já inclua as tarefas 7 e 8 (`scripts/xauxat/prepare-ios-libs.sh`).
- Commits em inglês, um por tarefa, no fim de cada tarefa.

## Review Focus

1. **Toque que a app não reconhece** (perfil de disfarce ativo, dados apagados, `cap` desconhecido, assinatura inválida): tem de mostrar "XauXat call", terminar em 1 s, nunca revelar um contacto e nunca falhar o relato ao CallKit. Teste na tarefa 15; limpeza do registo nas tarefas 5 e 12.
2. **Relógios desalinhados em mais de 120 s** entre quem liga, o serviço e o destinatário: o toque é recusado como `stale`; a chamada segue pelo caminho antigo e a app não repete o pedido. Testes nas tarefas 5 e 14.
3. **O mesmo convite chega pelos dois caminhos** (push `voip` e NSE): uma única chamada no CallKit. Depende do UUID determinístico. Testes nas tarefas 7 e 15.
4. **O serviço perdeu o registo** (reinício com volume novo, APNs devolveu 410, expirou): quem liga recebe 404 e volta a anunciar a chave no máximo uma vez por 24 h; o destinatário volta a registar-se e a enviar todos os `cap`. Testes nas tarefas 5, 12 e 13.
5. **Quem liga desiste, ou o Tor do destinatário nunca arranca:** a chamada mostrada pelo toque termina sozinha em `ts + 90 s`. Teste na tarefa 15.

---

## Fase 1 — Serviço `server/call-wake`

Estrutura:

```text
server/call-wake/
  go.mod
  cmd/xauxat-call-wake/main.go     configuração por ambiente, arranque, paragem limpa
  internal/wire/                   formatos, mensagens assinadas, validação
  internal/store/                  persistência bbolt
  internal/limit/                  limites por cap e cache de repetição
  internal/apns/                   token JWT do fornecedor e envio voip
  internal/api/                    handlers HTTP
  testdata/vectors.json            vetores partilhados com os testes Swift
  Dockerfile  docker-compose.yml  entrypoint.sh  .env.example  README.md
```

### Task 1: Formatos e vetores partilhados

**Files:**
- Create: `server/call-wake/go.mod` (módulo `github.com/eXsoria/XauXat/server/call-wake`, versão estável atual do Go)
- Create: `server/call-wake/internal/wire/wire.go`
- Create: `server/call-wake/testdata/vectors.json`
- Test: `server/call-wake/internal/wire/wire_test.go`

**Interfaces:**
- Produces:
  - `func ID(pub ed25519.PublicKey) string`
  - `func DecodeKey(s string) (ed25519.PublicKey, error)`
  - `func DecodeSig(s string) ([]byte, error)`
  - `func ValidToken(s string) bool`, `func ValidEnv(s string) bool`, `func ValidCall(s string) bool`
  - `func RegisterMsg(reg, token, env string, ts int64) []byte`
  - `func CapAddMsg(reg, cap, ringKey string, ts int64) []byte`
  - `func CapRemoveMsg(reg, cap string, ts int64) []byte`
  - `func RingMsg(cap, call string, ts int64) []byte`
  - `testdata/vectors.json`: `{"reg":{"seed","key","id"},"ring":{"seed","key","id"},"token","env","call","ts","messages":{"register","cap_add","cap_remove","ring"},"signatures":{…as mesmas quatro chaves…}}`, com mensagens em texto e o resto em base64url.

- [ ] **Step 1: Escrever os testes que falham**

```go
func TestIDIsFirst16BytesOfSHA256(t *testing.T) {
	pub := ed25519.NewKeyFromSeed(bytes.Repeat([]byte{1}, 32)).Public().(ed25519.PublicKey)
	sum := sha256.Sum256(pub)
	if got := ID(pub); got != base64.RawURLEncoding.EncodeToString(sum[:16]) || len(got) != 22 {
		t.Fatalf("id = %q", got)
	}
}

func TestRingMsgLayout(t *testing.T) {
	got := string(RingMsg("CAP", "0f8fad5b-d9cb-469f-a165-70867728950e", 1798300000))
	want := "xauxat-call-wake/v1/ring\nCAP\n0f8fad5b-d9cb-469f-a165-70867728950e\n1798300000"
	if got != want { t.Fatalf("got %q", got) }
}

func TestValidation(t *testing.T) {
	if !ValidToken(strings.Repeat("a", 64)) || ValidToken(strings.Repeat("A", 64)) || ValidToken(strings.Repeat("a", 63)) { t.Fatal("token") }
	if !ValidEnv("production") || !ValidEnv("sandbox") || ValidEnv("dev") { t.Fatal("env") }
	if !ValidCall("0f8fad5b-d9cb-469f-a165-70867728950e") || ValidCall("0F8FAD5B-D9CB-469F-A165-70867728950E") { t.Fatal("call") }
	if _, err := DecodeKey(strings.Repeat("A", 42)); err == nil { t.Fatal("short key accepted") }
}

func TestVectorsFileMatches(t *testing.T) // lê testdata/vectors.json; para cada mensagem: texto == *Msg(...) e ed25519.Verify(chave, texto, assinatura)
```

- [ ] **Step 2: Correr e confirmar a falha**

Run: `cd server/call-wake && go test ./internal/wire/`
Expected: FAIL, `undefined: ID`

- [ ] **Step 3: Implementar `wire.go`** com as assinaturas acima. `ValidToken` aceita `^[0-9a-f]{64,200}$`.

- [ ] **Step 4: Gerar `testdata/vectors.json`** com um teste auxiliar `TestWriteVectors` que só escreve quando `UPDATE_VECTORS=1`. Sementes: 32 bytes `0x01` (registo) e 32 bytes `0x02` (toque); `token` = 64 × `a`; `env` = `sandbox`; `call` = `0f8fad5b-d9cb-469f-a165-70867728950e`; `ts` = `1798300000`.

Run: `UPDATE_VECTORS=1 go test ./internal/wire/ -run TestWriteVectors`

- [ ] **Step 5: Correr tudo**

Run: `go vet ./... && go test ./internal/wire/`
Expected: PASS

- [ ] **Step 6: Commit** — `git commit -m "Add call wake wire format and shared test vectors"`

### Task 2: Persistência

**Files:**
- Create: `server/call-wake/internal/store/store.go`
- Test: `server/call-wake/internal/store/store_test.go`

**Interfaces:**
- Consumes: `wire.ID`
- Produces:
  - `type Registration struct { ID string; Key ed25519.PublicKey; Token, Env string; Updated time.Time }`
  - `type Capability struct { ID, Reg string; RingKey ed25519.PublicKey }`
  - `var ErrUnknownRegistration, ErrCapLimit, ErrFull error`
  - `func Open(path string) (*Store, error)`, `func (s *Store) Close() error`
  - `func (s *Store) PutRegistration(r Registration, maxRegistrations int) (created bool, err error)` — `created` é falso quando já existia um registo com o mesmo `ID`; nesse caso os `cap` ficam
  - `func (s *Store) Registration(id string) (Registration, bool, error)`
  - `func (s *Store) DeleteRegistration(id string) error`
  - `func (s *Store) ForgetToken(token string) error`
  - `func (s *Store) AddCapability(c Capability, maxPerRegistration int) error`
  - `func (s *Store) RemoveCapability(reg, cap string) error`
  - `func (s *Store) Capability(id string) (Capability, Registration, bool, error)`
  - `func (s *Store) Expire(before time.Time) (int, error)`

Quatro buckets bbolt: `reg` (id → registo), `tok` (token → id), `cap` (id → capacidade), `regcap` (`reg/cap` → vazio, para apagar em cascata). Cada operação é uma transação.

- [ ] **Step 1: Escrever os testes que falham** (cada um abre uma base em `t.TempDir()`)

```go
func TestPutRegistrationReplacesOtherHolderOfSameToken(t *testing.T)
// regista A com token T e um cap; regista B com o mesmo T
// → Registration(A) não existe, Capability(capDeA) não existe, Registration(B) existe, created == true
func TestPutRegistrationRefreshKeepsCapabilities(t *testing.T)
// regista A, junta um cap, regista A outra vez com outro token → created == false, o cap continua, o índice do token antigo desaparece
func TestAddCapabilityIsIdempotentAndBounded(t *testing.T)
// max 2: o mesmo cap duas vezes conta uma vez; o terceiro cap distinto devolve ErrCapLimit
func TestAddCapabilityUnknownRegistration(t *testing.T) // ErrUnknownRegistration
func TestDeleteRegistrationCascades(t *testing.T)       // caps e índice de token desaparecem
func TestForgetTokenDeletesItsRegistration(t *testing.T)
func TestRemoveCapabilityOnlyForOwner(t *testing.T)     // remover com outro reg não apaga
func TestExpireRemovesOnlyOlder(t *testing.T)           // devolve 1; o registo recente fica
func TestPutRegistrationFull(t *testing.T)              // max 1: segundo registo com outro token devolve ErrFull; renovar o primeiro passa
func TestSurvivesReopen(t *testing.T)
```

- [ ] **Step 2: Correr e confirmar a falha** — `go test ./internal/store/` → FAIL, `undefined: Open`
- [ ] **Step 3: Implementar `store.go`**
- [ ] **Step 4: Correr** — `go test ./internal/store/` → PASS
- [ ] **Step 5: Commit** — `git commit -m "Persist call wake registrations and capabilities"`

### Task 3: Limites e repetições

**Files:**
- Create: `server/call-wake/internal/limit/limit.go`
- Test: `server/call-wake/internal/limit/limit_test.go`

**Interfaces:**
- Produces:
  - `type Verdict int` com `Allow`, `Duplicate`, `Limited`
  - `func NewRing(perMinute, perHour int, replay time.Duration, now func() time.Time) *Ring`
  - `func (r *Ring) Check(cap, call string) Verdict` (seguro para uso concorrente; memória limitada por limpeza das entradas com mais de 1 hora)

- [ ] **Step 1: Escrever os testes que falham**

```go
func TestSameCallIsDuplicateWithinReplayWindow(t *testing.T)
// Check(c,"x") = Allow; +10s Check(c,"x") = Duplicate; +301s Check(c,"x") = Allow
func TestPerMinuteLimit(t *testing.T)   // NewRing(3,30,…): 3 chamadas distintas Allow, a 4.ª Limited; +61s volta a Allow
func TestPerHourLimit(t *testing.T)     // 30 espaçadas de 61s Allow; a 31.ª dentro da hora Limited
func TestDuplicateDoesNotConsumeBudget(t *testing.T)
func TestCapsAreIndependent(t *testing.T)
```

- [ ] **Step 2: Correr e confirmar a falha** — `go test ./internal/limit/` → FAIL
- [ ] **Step 3: Implementar `limit.go`**
- [ ] **Step 4: Correr** — `go test -race ./internal/limit/` → PASS
- [ ] **Step 5: Commit** — `git commit -m "Rate limit and deduplicate call wake rings"`

### Task 4: Envio APNs `voip`

**Files:**
- Create: `server/call-wake/internal/apns/apns.go`
- Test: `server/call-wake/internal/apns/apns_test.go`

**Interfaces:**
- Produces:
  - `var ErrTokenGone, ErrTemporary error`
  - `func New(keyPEM []byte, keyID, teamID, topic string, client *http.Client, hosts map[string]string, now func() time.Time) (*Sender, error)` — `hosts` mapeia `production` e `sandbox` para a base do URL; em produção `https://api.push.apple.com` e `https://api.sandbox.push.apple.com`
  - `func (s *Sender) Ring(ctx context.Context, token, env string, payload []byte, expires time.Time) error`

JWT ES256 com cabeçalho `{"alg":"ES256","kid":keyID}` e corpo `{"iss":teamID,"iat":…}`, reutilizado durante 50 minutos. Resposta 200 é sucesso. `410`, ou `400` com `reason` igual a `BadDeviceToken`, `Unregistered` ou `DeviceTokenNotForTopic`, devolve `ErrTokenGone`. `403` com `ExpiredProviderToken` renova o JWT e repete uma vez. O resto devolve `ErrTemporary`.

- [ ] **Step 1: Escrever os testes que falham** (servidor `httptest` com `EnableHTTP2 = true` e `StartTLS()`, cliente `srv.Client()`, chave P-256 gerada no teste)

```go
func TestRingSendsVoipHeadersAndBody(t *testing.T)
// path == "/3/device/"+token; apns-push-type == "voip"; apns-topic == "pt.exsoria.xauxat.voip";
// apns-priority == "10"; apns-expiration == strconv.FormatInt(expires.Unix(),10); corpo == payload; r.ProtoMajor == 2
func TestProviderTokenIsValidES256(t *testing.T)   // kid e iss corretos; assinatura verifica com a chave pública do teste
func TestProviderTokenReusedFor50Minutes(t *testing.T)
func TestTokenGoneMapping(t *testing.T)            // 410 e os três 400 → ErrTokenGone
func TestExpiredProviderTokenRetriesOnce(t *testing.T)
func TestServerErrorIsTemporary(t *testing.T)      // 500 e 429 → ErrTemporary
func TestUnknownEnvRejected(t *testing.T)
```

- [ ] **Step 2: Correr e confirmar a falha** — `go test ./internal/apns/` → FAIL
- [ ] **Step 3: Implementar `apns.go`**
- [ ] **Step 4: Correr** — `go test ./internal/apns/` → PASS
- [ ] **Step 5: Commit** — `git commit -m "Send voip pushes with APNs provider tokens"`

### Task 5: API HTTP e executável

**Files:**
- Create: `server/call-wake/internal/api/api.go`
- Create: `server/call-wake/cmd/xauxat-call-wake/main.go`
- Test: `server/call-wake/internal/api/api_test.go`

**Interfaces:**
- Consumes: `wire.*`, `store.*`, `limit.Ring`, `apns.ErrTokenGone`
- Produces:
  - `type Pusher interface { Ring(ctx context.Context, token, env string, payload []byte, expires time.Time) error }`
  - `func New(st *store.Store, lim *limit.Ring, push Pusher, now func() time.Time) http.Handler`
  - `main`: lê `CALL_WAKE_LISTEN` (omissão `:8080`), `CALL_WAKE_DB`, `APNS_KEY_FILE`, `APNS_KEY_ID`, `APNS_TEAM_ID`, `APNS_VOIP_TOPIC`; corre `store.Expire(now − 45 dias)` de hora a hora; termina com `SIGINT`/`SIGTERM` em 10 s.

Regras de `/v1/ring`, por esta ordem: validar formato → procurar `cap` (404) → verificar assinatura (403) → verificar `ts` (400 `stale`) → `limit.Check` (`Duplicate` devolve 202 sem push; `Limited` devolve 429) → enviar push com o corpo `{"v":1,"cap","call","ts","sig"}`. `ErrTokenGone` apaga o registo e devolve 404 `unknown_cap`. Outro erro devolve 502.

- [ ] **Step 1: Escrever os testes que falham** (`Pusher` falso que grava as chamadas; relógio fixo em `1798300000`; pedidos construídos a partir de `testdata/vectors.json`)

```go
func TestRegisterThenRingPushesSignedPayload(t *testing.T)
// 201 no register, 204 no cap/add, 202 no ring; o Pusher recebeu token e env do vetor,
// expires == ts+60 e um corpo JSON com v==1 e os mesmos cap, call, ts, sig do pedido
func TestRingUnknownCap(t *testing.T)            // 404 {"error":"unknown_cap"}; Pusher sem chamadas
func TestRingBadSignature(t *testing.T)          // 403 bad_signature
func TestRingStale(t *testing.T)                 // ts = agora−121 → 400 stale; ts = agora+121 → 400 stale
func TestRingDuplicateDoesNotPushTwice(t *testing.T)   // duas vezes 202; uma chamada ao Pusher
func TestRingRateLimited(t *testing.T)           // 4.ª chamada distinta no mesmo minuto → 429
func TestRingTokenGoneDropsRegistration(t *testing.T)  // Pusher devolve ErrTokenGone → 404 unknown_cap; o register seguinte devolve 201
func TestRegisterRefreshIs204AndKeepsCaps(t *testing.T) // segundo register com a mesma chave → 204; ring continua a devolver 202
func TestRingPushFailure(t *testing.T)           // erro genérico → 502 push_failed
func TestRegisterRejectsMismatchedSignature(t *testing.T)   // assinado por outra chave → 403
func TestRegisterStale(t *testing.T)             // ts = agora−301 → 400 stale
func TestCapAddUnknownRegistration(t *testing.T) // 404 unknown_registration
func TestCapAddLimit(t *testing.T)               // 409 cap_limit
func TestCapRemoveThenRing(t *testing.T)         // depois de remover, ring → 404
func TestForgetAlways204(t *testing.T)           // token desconhecido → 204; token registado → 204 e ring → 404
func TestBodyTooLarge(t *testing.T)              // 2049 bytes → 413
func TestOnlyPostAndHealth(t *testing.T)         // GET /v1/ring → 405; GET /healthz → 200 "ok"
func TestNothingSensitiveLogged(t *testing.T)    // captura o log durante um fluxo completo; não contém token, reg, cap nem call
```

- [ ] **Step 2: Correr e confirmar a falha** — `go test ./internal/api/` → FAIL
- [ ] **Step 3: Implementar `api.go` e `main.go`**
- [ ] **Step 4: Correr** — `go vet ./... && go test -race ./...` → PASS
- [ ] **Step 5: Commit** — `git commit -m "Serve the call wake registration and ring API"`

### Task 6: Imagem, Compose, CI e operação

**Files:**
- Create: `server/call-wake/Dockerfile`, `docker-compose.yml`, `entrypoint.sh`, `.env.example`, `README.md`
- Create: `.github/workflows/xauxat-call-wake.yml`
- Modify: `server/ntf/README.md` (a secção "Calls while Tor is unavailable" passa a remeter para `server/call-wake/README.md` e a dizer o que continua por fazer: o canal SMP dedicado)

**Interfaces:**
- Produces: serviço em `127.0.0.1:8081` no anfitrião; onion a apontar a porta 80 para `127.0.0.1:8081`.

Conteúdo decidido:
- `Dockerfile`: compilação em duas fases, binário estático (`CGO_ENABLED=0`), imagem final sem shell de rede, utilizador não-root, imagens-base fixadas por digest.
- `docker-compose.yml`: um serviço `call-wake`, `ports: ["127.0.0.1:8081:8080"]`, volume `call-wake-state` em `/var/lib/xauxat-call-wake`, segredo `apns_key`, `restart: unless-stopped`, `healthcheck` a `GET /healthz`.
- `entrypoint.sh`: exige todas as variáveis, recusa `APNS_VOIP_TOPIC` diferente de `pt.exsoria.xauxat.voip`, recusa `.p8` ilegível (mesmos códigos de saída 64 e 66 de `server/ntf/entrypoint.sh`).
- `README.md`: primeira instalação; bloco `torrc` abaixo; como obter o endereço onion e preencher `XAUXAT_CALL_WAKE_ONION`; rotação da chave APNs (remete para o `ntf`); cópia de segurança do volume e de `/var/lib/tor/xauxat-call-wake/`; fronteira de privacidade (o serviço vê tokens PushKit, o número de `cap` por token e as horas dos toques; não vê quem liga nem o conteúdo); recomendação de `HiddenServicePoWDefensesEnabled 1`.

```text
HiddenServiceDir /var/lib/tor/xauxat-call-wake/
HiddenServiceVersion 3
HiddenServicePort 80 127.0.0.1:8081
HiddenServicePoWDefensesEnabled 1
```

- Workflow `xauxat-call-wake.yml`, com os mesmos gatilhos e permissões de `xauxat-ntf-server.yml` mas para `server/call-wake/**`: `go vet ./...`, `go test -race ./...`, `docker compose -f server/call-wake/docker-compose.yml config --quiet` com variáveis de exemplo, `docker build`.

- [ ] **Step 1: Escrever os ficheiros acima**
- [ ] **Step 2: Validar localmente**

Run: `cd server/call-wake && APNS_KEY_FILE=./.env.example APNS_KEY_ID=X APNS_TEAM_ID=X docker compose config --quiet && docker build -t xauxat-call-wake:test .`
Expected: sem erros

- [ ] **Step 3: Teste de fumo do contentor**

Run: `docker run --rm -e APNS_VOIP_TOPIC=wrong xauxat-call-wake:test; echo $?`
Expected: `64`

- [ ] **Step 4: Commit** — `git commit -m "Package and document the call wake service"`

---

## Fase 2 — Núcleo Haskell

Testes: `cabal test simplex-chat-test --test-show-details=direct --test-option=--match --test-option="<nome>"` (GHC 9.6.3). Se a máquina não tiver o toolchain, estes testes correm no CI; não avançar para a fase 3 sem eles verdes.

### Task 7: UUID de chamada escolhido por quem liga

**Files:**
- Modify: `src/Simplex/Chat/Call.hs` (junto de `newtype CallId`, linha 94)
- Modify: `src/Simplex/Chat/Controller.hs:413`
- Modify: `src/Simplex/Chat/Library/Commands.hs:1458-1482` e `:5555`
- Modify: `src/Simplex/Chat/Library/Subscriber.hs:2966`
- Test: `tests/ProtocolTests.hs`, `tests/ChatTests/Direct.hs` (junto de `testNegotiateCall`, linha 1309)

**Interfaces:**
- Produces:
  - `callIdFromUUID :: UUID -> CallId`
  - `callUUIDFromCallId :: CallId -> Maybe Text` (`Nothing` se o `CallId` não tiver exatamente 16 bytes)
  - `APISendCallInvitation ContactId (Maybe UUID) CallType`
  - sintaxe: `/_call invite @<contactId> [id=<uuid> ]<callType json>`
  - quem recebe: `callUUID` = `callUUIDFromCallId callId`, com UUID aleatório apenas quando devolve `Nothing`

- [ ] **Step 1: Escrever os testes que falham**

Em `tests/ProtocolTests.hs`, novo `describe "call ids"`:

```haskell
it "derives the same UUID on both sides" $ do
  let Just u = UUID.fromText "0f8fad5b-d9cb-469f-a165-70867728950e"
  callUUIDFromCallId (callIdFromUUID u) `shouldBe` Just "0f8fad5b-d9cb-469f-a165-70867728950e"
it "ignores call ids that are not 16 bytes" $
  callUUIDFromCallId (CallId "short") `shouldBe` Nothing
```

Em `tests/ChatTests/Direct.hs`, `it "call invitation with caller id" testCallInvitationId`: cópia do início de `testNegotiateCall` em que a Alice envia `/_call invite @2 id=0f8fad5b-d9cb-469f-a165-70867728950e <mesmo json>`, recebe `ok`, e o Bob vê as mesmas linhas de convite que em `testNegotiateCall`. Um segundo caso envia `id=not-a-uuid` e espera erro de sintaxe.

- [ ] **Step 2: Correr e confirmar a falha** — `--test-option="call id"` → falha de compilação (`callIdFromUUID` não existe)
- [ ] **Step 3: Implementar.** Quem liga usa `callIdFromUUID u` quando o parâmetro existe e 16 bytes aleatórios quando não existe. O `callUUID` local de quem liga não muda.
- [ ] **Step 4: Correr** — `--test-option="call"` → PASS, incluindo `negotiate call`
- [ ] **Step 5: Commit** — `git commit -m "Let the caller choose the call UUID shared by both devices"`

### Task 8: Evento `x.call.ring.key`

**Files:**
- Modify: `src/Simplex/Chat/Protocol.hs` (construtor junto à linha 533; tag 1115; `strEncode` 1178; `strDecode` 1242; `toCMEventTag` 1302; parser 1477; encoder 1551)
- Modify: `src/Simplex/Chat/Controller.hs` (comando junto à linha 419; evento junto à linha 1015)
- Modify: `src/Simplex/Chat/Library/Commands.hs` (handler junto à linha 1533; parser junto à linha 5561)
- Modify: `src/Simplex/Chat/Library/Subscriber.hs:560-564` (despacho) e novo `xCallRingKey`
- Modify: `src/Simplex/Chat/View.hs:523`
- Modify: `bots/src/API/Docs/Commands.hs` (lista `undocumentedCommands`), `bots/src/API/Docs/Events.hs` (lista de eventos não documentados onde está `CEvtCallInvitation`)
- Test: `tests/ProtocolTests.hs`, `tests/ChatTests/Direct.hs`

**Interfaces:**
- Produces:
  - `XCallRingKey :: Text -> ChatMsgEvent 'Json`, tag `x.call.ring.key`, parâmetros `{"ringKey": "<43 caracteres base64url>"}`
  - `APISendCallRingKey ContactId Text`, sintaxe `/_call ring_key @<contactId> <ringKey>`, resposta `ok`
  - `CEvtCallRingKey {user :: User, contact :: Contact, ringKey :: Text}` (JSON com tag `callRingKey`)
  - sem notificação nem recibo de entrega: `hasNotification` e `hasDeliveryReceipt` ficam `False`
  - terminal: `<nome> shared a call wake key`

O comando valida 43 caracteres de `[A-Za-z0-9_-]`, exige contacto direto pronto e usa `assertDirectAllowed user MDSnd ct XCallRingKey_`. Não depende de haver chamada em curso. Quem recebe valida o mesmo formato; se falhar, `messageError "x.call.ring.key: invalid key"` e nenhum evento.

- [ ] **Step 1: Escrever os testes que falham**

`tests/ProtocolTests.hs`, em `decodeChatMessageTest`, junto de `it "x.ok"` (linha 362) e com o mesmo operador `#==#`: `"{\"v\":\"1\",\"event\":\"x.call.ring.key\",\"params\":{\"ringKey\":\"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA\"}}" #==# XCallRingKey "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"`. O ficheiro ainda não tem casos `x.call.*`.

`tests/ChatTests/Direct.hs`, `it "share call wake key" testCallRingKey`:

```haskell
alice ##> ("/_call ring_key @2 " <> replicate 43 'A')
alice <## "ok"
bob <## "alice shared a call wake key"
alice ##> "/_call ring_key @2 tooshort"
alice <## "bad chat command: …"   -- copiar a mensagem exata do parser
```

- [ ] **Step 2: Correr e confirmar a falha** — `--test-option="call wake key"` → falha de compilação
- [ ] **Step 3: Implementar**
- [ ] **Step 4: Correr** — `--test-option="call"`, `--test-option="API"` (testes de documentação da API) → PASS
- [ ] **Step 5: Commit** — `git commit -m "Add a hidden contact event that shares a call wake key"`

---

## Fase 3 — iOS

Testes puros: `scripts/ios/test-call-wake.sh` compila com `swiftc` os ficheiros novos sem dependências (só Foundation e CryptoKit) mais `scripts/ios/call-wake-tests/main.swift`, e corre o binário em macOS. O `main.swift` usa o padrão `check(_:_:)` de `scripts/ios/support-model-tests/main.swift`. Todos os ficheiros novos em `apps/ios/SimpleXChat/` entram no target `SimpleXChat`; os de `apps/ios/Shared/` entram no target da app (`project.pbxproj`).

### Task 9: Protocolo em Swift

**Files:**
- Create: `apps/ios/SimpleXChat/XauXatCallWakeProtocol.swift`
- Create: `scripts/ios/test-call-wake.sh`, `scripts/ios/call-wake-tests/main.swift`
- Modify: `.github/workflows/xauxat-ios.yml` (no job `call-ice-recovery`: `- run: bash scripts/ios/test-call-wake.sh`)
- Modify: `apps/ios/SimpleX.xcodeproj/project.pbxproj`

**Interfaces:**
- Consumes: `server/call-wake/testdata/vectors.json`
- Produces:

```swift
public enum XauXatCallWake {
    public static let ringLifetime: TimeInterval = 90
    public static let ringSkew: TimeInterval = 120
    public static func b64url(_ data: Data) -> String
    public static func data(b64url: String) -> Data?
    public static func id(publicKey: Data) -> String
    public static func publicKey(privateKey: Data) -> Data?
    public static func newPrivateKey() -> Data
    public static func sign(_ message: Data, privateKey: Data) -> Data?
    public static func registerMessage(reg: String, token: String, env: String, ts: Int64) -> Data
    public static func capAddMessage(reg: String, cap: String, ringKey: String, ts: Int64) -> Data
    public static func capRemoveMessage(reg: String, cap: String, ts: Int64) -> Data
    public static func ringMessage(cap: String, call: String, ts: Int64) -> Data
}

public struct XauXatCallWakeRing: Equatable {
    public let cap: String
    public let call: UUID
    public let ts: Int64
    public let sig: Data
    public init?(payload: [AnyHashable: Any])                 // nil se v != 1 ou algum campo estiver malformado
    public static func signed(privateKey: Data, call: UUID, ts: Int64) -> XauXatCallWakeRing?
    public func verify(ringKey: Data, now: Date) -> Bool      // assinatura válida e |now − ts| <= ringSkew
    public var body: [String: Any]                            // cap, call (minúsculas), ts, sig
}
```

- [ ] **Step 1: Escrever os testes que falham** em `scripts/ios/call-wake-tests/main.swift` (o script passa o caminho de `vectors.json` como argumento)

```swift
// vetores
check(XauXatCallWake.id(publicKey: regKey) == vectors.reg.id, "reg id must match the service")
check(XauXatCallWake.id(publicKey: ringKey) == vectors.ring.id, "cap id must match the service")
check(XauXatCallWake.publicKey(privateKey: ringSeed) == ringKey, "seed must derive the vector key")
check(String(decoding: XauXatCallWake.ringMessage(cap: vectors.ring.id, call: vectors.call, ts: vectors.ts), as: UTF8.self) == vectors.messages.ring, "ring message layout")
// …o mesmo para register, cap_add, cap_remove
// toque
let vectorRing = XauXatCallWakeRing(payload: ["v": 1, "cap": vectors.ring.id, "call": vectors.call, "ts": vectors.ts, "sig": vectors.signatures.ring])!
let at = Date(timeIntervalSince1970: TimeInterval(vectors.ts))
check(vectorRing.verify(ringKey: ringKey, now: at), "service-signed ring must verify")
check(!vectorRing.verify(ringKey: regKey, now: at), "wrong key must fail")
check(vectorRing.verify(ringKey: ringKey, now: at.addingTimeInterval(120)), "skew limit is inclusive")
check(!vectorRing.verify(ringKey: ringKey, now: at.addingTimeInterval(121)), "late ring must fail")
check(!vectorRing.verify(ringKey: ringKey, now: at.addingTimeInterval(-121)), "future ring must fail")
let mine = XauXatCallWakeRing.signed(privateKey: ringSeed, call: UUID(uuidString: vectors.call)!, ts: vectors.ts)!
check(mine.verify(ringKey: ringKey, now: at), "own signature must round-trip")
check(mine.body["call"] as? String == vectors.call, "call must be lowercase")
// payloads recusados
check(XauXatCallWakeRing(payload: ["v": 2, "cap": vectors.ring.id, "call": vectors.call, "ts": vectors.ts, "sig": vectors.signatures.ring]) == nil, "unknown version")
check(XauXatCallWakeRing(payload: ["contactId": "@1", "callUUID": vectors.call]) == nil, "NSE payload is not a wake ring")
check(XauXatCallWakeRing(payload: ["v": 1, "cap": vectors.ring.id, "call": "nope", "ts": vectors.ts, "sig": vectors.signatures.ring]) == nil, "bad uuid")
```

- [ ] **Step 2: Correr e confirmar a falha** — `bash scripts/ios/test-call-wake.sh` → erro de compilação
- [ ] **Step 3: Implementar** com `Curve25519.Signing` e `SHA256` do CryptoKit
- [ ] **Step 4: Correr** — `bash scripts/ios/test-call-wake.sh` → todas as verificações passam
- [ ] **Step 5: Commit** — `git commit -m "Add the call wake protocol to the iOS shared framework"`

### Task 10: Estado local por perfil

**Files:**
- Create: `apps/ios/SimpleXChat/XauXatCallWakeState.swift`
- Modify: `apps/ios/SimpleXChat/KeyChain.swift` (itens `callWake` e `callWake.localProfile`, no padrão de `PRIMARY_CONTACT_INVITE_POLICIES_ITEM` e `kcContactInvitePolicies`, linha 553)
- Modify: `scripts/ios/test-call-wake.sh`, `scripts/ios/call-wake-tests/main.swift`, `project.pbxproj`

**Interfaces:**
- Consumes: `XauXatCallWake.id`, `XauXatCallWake.newPrivateKey`, `XauXatCallWake.publicKey`
- Produces:

```swift
public struct XauXatCallWakeState: Codable, Equatable {
    public struct Registration: Codable, Equatable { public var token: String; public var environment: String; public var at: Date }
    public struct Outgoing: Codable, Equatable { public var privateKey: Data; public var announcedAt: Date?; public var unknownAt: Date? }
    public struct Incoming: Codable, Equatable { public var chatId: String; public var ringKey: Data; public var registered: Bool }
    public var registrationKey: Data?
    public var registration: Registration?
    public var outgoing: [String: Outgoing]        // por chatId ("@123")
    public var incoming: [String: Incoming]        // por cap
    public var pendingRemovals: [String]           // caps a remover no serviço
    public init()
    public mutating func ensureRegistrationKey() -> Data
    public mutating func outgoingKey(chatId: String) -> Data                       // cria se faltar
    public mutating func acceptPeerKey(chatId: String, ringKey: Data) -> Bool      // false se nada mudou
    public mutating func removeContact(chatId: String)
    public mutating func registered(token: String, environment: String, at: Date, created: Bool)  // created == true marca todos os incoming como registered == false
    public mutating func registrationLost()                                        // registration = nil; incoming todos por registar
    public func shouldAnnounce(chatId: String, now: Date) -> Bool                  // nunca anunciado, ou unknownAt posterior a announcedAt e announcedAt com mais de 24 h
}

// KeyChain.swift
public func xauXatCallWakeState() -> XauXatCallWakeState
public func xauXatCallWakeUpdate<T>(_ body: (inout XauXatCallWakeState) -> T) -> T   // ler, alterar e gravar sob um único lock
public func xauXatCallWakeIncoming(cap: String) -> XauXatCallWakeState.Incoming?
```

`XauXatCallWakeState.swift` fica puro (Foundation e o protocolo). As três funções de acesso vivem em `KeyChain.swift`; o binário de teste fornece as mesmas três em memória, em `scripts/ios/call-wake-tests/Storage.swift`.

`acceptPeerKey` substitui a chave anterior do mesmo `chatId`: o `cap` antigo vai para `pendingRemovals` e sai de `incoming`. `removeContact` apaga a chave de saída e move todos os `cap` desse `chatId` para `pendingRemovals`. O estado é guardado como JSON no Keychain do perfil ativo, com `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` (já é a política do ficheiro).

- [ ] **Step 1: Escrever os testes que falham** (só a estrutura e as mutações; a ligação ao Keychain não entra no binário de teste)

```swift
var s = XauXatCallWakeState()
let k1 = s.outgoingKey(chatId: "@1")
check(s.outgoingKey(chatId: "@1") == k1, "outgoing key must be stable")
check(s.shouldAnnounce(chatId: "@1", now: t0), "new key must be announced")
s.outgoing["@1"]!.announcedAt = t0
check(!s.shouldAnnounce(chatId: "@1", now: t0.addingTimeInterval(90_000)), "announced key stays quiet")
s.outgoing["@1"]!.unknownAt = t0.addingTimeInterval(60)
check(!s.shouldAnnounce(chatId: "@1", now: t0.addingTimeInterval(3_600)), "re-announce waits 24 hours")
check(s.shouldAnnounce(chatId: "@1", now: t0.addingTimeInterval(86_401)), "re-announce after 24 hours")

check(s.acceptPeerKey(chatId: "@2", ringKey: peerA), "first peer key is a change")
check(!s.acceptPeerKey(chatId: "@2", ringKey: peerA), "same key is not a change")
let capA = XauXatCallWake.id(publicKey: peerA), capB = XauXatCallWake.id(publicKey: peerB)
s.incoming[capA]!.registered = true
check(s.acceptPeerKey(chatId: "@2", ringKey: peerB), "rotated key is a change")
check(s.incoming[capA] == nil && s.pendingRemovals == [capA] && s.incoming[capB]?.registered == false, "rotation queues the old cap")

s.registered(token: "aa", environment: "sandbox", at: t0, created: true)
check(s.incoming[capB]?.registered == false, "a created registration re-sends every cap")
s.incoming[capB]!.registered = true
s.registered(token: "aa", environment: "sandbox", at: t0.addingTimeInterval(60), created: false)
check(s.incoming[capB]?.registered == true && s.registration?.at == t0.addingTimeInterval(60), "a refresh keeps caps")
s.registrationLost()
check(s.registration == nil && s.incoming[capB]?.registered == false, "lost registration re-sends every cap")

s.removeContact(chatId: "@2")
check(s.incoming.isEmpty && s.pendingRemovals.contains(capB), "removed contact revokes its cap")
check(try JSONDecoder().decode(XauXatCallWakeState.self, from: JSONEncoder().encode(s)) == s, "state must round-trip")
```

- [ ] **Step 2: Correr e confirmar a falha** — `bash scripts/ios/test-call-wake.sh` → erro de compilação
- [ ] **Step 3: Implementar a estrutura e a ligação ao Keychain**
- [ ] **Step 4: Correr** — `bash scripts/ios/test-call-wake.sh` → PASS
- [ ] **Step 5: Commit** — `git commit -m "Store call wake keys per profile in the Keychain"`

### Task 11: Cliente HTTP pelo túnel SOCKS do Tor

**Files:**
- Create: `apps/ios/Shared/Model/XauXatCallWakeHTTP.swift` (puro)
- Create: `apps/ios/Shared/Model/XauXatCallWakeClient.swift`
- Modify: `apps/ios/Shared/Model/EmbeddedTorManager.swift:1535-1640` (`TorSOCKSProbe.run` e os auxiliares privados `send`, `receive(maximum:from:)`)
- Modify: `apps/ios/SimpleX--iOS--Info.plist`, `apps/ios/Release.xcconfig`, `apps/ios/Debug.xcconfig`
- Modify: `scripts/ios/test-call-wake.sh`, `scripts/ios/call-wake-tests/main.swift`, `project.pbxproj`

**Interfaces:**
- Produces:

```swift
// XauXatCallWakeHTTP.swift
func xauXatCallWakeOnion(_ value: Any?) -> String?     // 56 caracteres [a-z2-7] + ".onion"; nil para vazio ou "$(…)" por resolver
enum XauXatCallWakeFailure: Error, Equatable { case notConfigured, torUnavailable, transport, status(Int, String?) }
enum XauXatCallWakeHTTP {
    static func request(host: String, path: String, json: Data) -> Data
    static func response(_ data: Data) -> (status: Int, error: String?)?    // nil se a resposta estiver incompleta ou malformada
}

// EmbeddedTorManager.swift
extension TorSOCKSProbe {
    static func open(port: UInt16, timeout: TimeInterval, host: String, relayPort: UInt16) async throws -> NWConnection
    static func send(_ data: Data, on connection: NWConnection) async throws          // deixa de ser private
    static func receiveAll(from connection: NWConnection, limit: Int) async throws -> Data
}

// XauXatCallWakeClient.swift
enum XauXatCallWakeClient {
    static var onion: String? { get }                   // lê a chave "XauXatCallWakeOnion" do Info.plist
    @discardableResult
    static func post(_ path: String, _ body: [String: Any], timeout: TimeInterval = 20) async throws -> Int   // devolve o estado 2xx
}
```

`TorSOCKSProbe.run(port:timeout:host:relayPort:)` passa a ser `open` seguido de `cancel`, sem mudar de comportamento. `post` obtém a porta com `EmbeddedTorManager.shared.readyBefore(_:maxAge: 15)`, abre o túnel para `onion:80`, envia o pedido com `Connection: close`, lê até 4096 bytes e fecha. Devolve o estado quando está entre 200 e 299 (o registo distingue 201 de 204) e lança `.status` nos restantes. `Info.plist`: `XauXatCallWakeOnion = $(XAUXAT_CALL_WAKE_ONION)`. `Debug.xcconfig`: `XAUXAT_CALL_WAKE_ONION =`. `Release.xcconfig` recebe o endereço depois de o serviço estar instalado (tarefa 16).

- [ ] **Step 1: Escrever os testes que falham**

```swift
let onion = String(repeating: "a", count: 56) + ".onion"
check(xauXatCallWakeOnion(onion) == onion, "valid onion")
for bad: Any? in [nil, "", "$(XAUXAT_CALL_WAKE_ONION)", "example.com", String(repeating: "a", count: 55) + ".onion", onion.uppercased(), onion + ":80"] {
    check(xauXatCallWakeOnion(bad) == nil, "invalid onion must disable the feature")
}
let req = String(decoding: XauXatCallWakeHTTP.request(host: onion, path: "/v1/ring", json: Data("{}".utf8)), as: UTF8.self)
check(req == "POST /v1/ring HTTP/1.1\r\nHost: \(onion)\r\nContent-Type: application/json\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}", "request framing")
check(XauXatCallWakeHTTP.response(Data("HTTP/1.1 204 No Content\r\n\r\n".utf8))?.status == 204, "empty success")
let r = XauXatCallWakeHTTP.response(Data("HTTP/1.1 404 Not Found\r\nContent-Type: application/json\r\n\r\n{\"error\":\"unknown_cap\"}".utf8))
check(r?.status == 404 && r?.error == "unknown_cap", "error code is parsed")
check(XauXatCallWakeHTTP.response(Data("HTTP/1.1 20".utf8)) == nil, "truncated status line")
check(XauXatCallWakeHTTP.response(Data("garbage".utf8)) == nil, "not HTTP")
```

- [ ] **Step 2: Correr e confirmar a falha** — `bash scripts/ios/test-call-wake.sh` → erro de compilação
- [ ] **Step 3: Implementar o ficheiro puro, a refatoração do `TorSOCKSProbe` e o cliente**
- [ ] **Step 4: Correr** — `bash scripts/ios/test-call-wake.sh && bash scripts/ios/test-tor-recovery.sh && bash scripts/ios/test-startup-readiness.sh` → PASS (os dois últimos cobrem a sonda SOCKS existente)
- [ ] **Step 5: Commit** — `git commit -m "Reach the call wake service through the embedded Tor tunnel"`

### Task 12: Registo do token PushKit

**Files:**
- Create: `apps/ios/Shared/Model/XauXatCallWakeManager.swift`
- Create: `apps/ios/Shared/Model/XauXatCallWakeIntent.swift` (puro)
- Modify: `apps/ios/Shared/Views/Call/CallController.swift:221-224` (`didUpdate pushCredentials`) e novo `pushRegistry(_:didInvalidatePushTokenFor:)`
- Modify: `apps/ios/Shared/Model/SimpleXAPI.swift:1388` (no fim de `reconcileXauXatNotificationRegistration`, chamar `XauXatCallWakeManager.shared.reconcile()`)
- Modify: os pontos onde o perfil ativo muda, logo a seguir a `setXauXatStorageScope(...)`: `apps/ios/Shared/Views/LocalAuth/LocalAuthView.swift:250,338,356,415` e `apps/ios/Shared/SimpleXApp.swift:61` chamam `XauXatCallWakeManager.shared.scopeChanged()`
- Modify: `scripts/ios/test-call-wake.sh`, `scripts/ios/call-wake-tests/main.swift`, `project.pbxproj`

**Interfaces:**
- Consumes: `XauXatCallWakeClient.post`, `xauXatCallWakeUpdate`, `XauXatCallWake.*Message`, `pushEnvironment`, `xauXatNotificationModeIntent()`, `CallController.useCallKit()`, `xauXatStorageScope()`
- Produces:

```swift
enum XauXatCallWakeIntent: Equatable { case register, forget, none }
func xauXatCallWakeIntent(configured: Bool, primaryScope: Bool, instant: Bool, callKit: Bool,
                          token: String?, environment: String,
                          registration: XauXatCallWakeState.Registration?,
                          confirmed: Bool, now: Date) -> XauXatCallWakeIntent

@MainActor final class XauXatCallWakeManager {
    static let shared: XauXatCallWakeManager
    func pushTokenUpdated(_ token: Data?)     // guarda em hexadecimal minúsculo, repõe confirmed = false e chama reconcile()
    func scopeChanged()                       // repõe confirmed = false e chama reconcile()
    func reconcile()                          // uma operação de cada vez; nunca mostra erros ao utilizador
}
```

`confirmed` é um booleano em memória: diz que este processo já pôs o serviço no estado pretendido para o perfil, o token e o modo atuais. Volta a falso no arranque, quando o token muda, quando o perfil muda e quando o modo de notificações ou o CallKit mudam.

Regras de `xauXatCallWakeIntent`:
- sem `configured` ou sem `token` → `.none`.
- `wanted` = `primaryScope && instant && callKit`.
- `wanted` e (não `confirmed`, ou sem registo, ou token ou ambiente diferentes, ou registo com mais de 7 dias) → `.register`.
- não `wanted` e não `confirmed` → `.forget`.
- resto → `.none`.

`reconcile()` executa a intenção com o corpo e a assinatura do protocolo. Depois de `.register`, chama `state.registered(..., created: estado == 201)`. Depois de `.forget`, chama `state.registrationLost()` no perfil ativo. Em ambos os casos põe `confirmed = true`; uma falha de rede deixa `confirmed` em falso para a passagem seguinte. No perfil de disfarce o estado lido é o do disfarce, por isso a intenção é `.forget`: o token é o mesmo e o serviço apaga o registo do perfil principal. Ao voltar ao perfil principal, `confirmed` em falso obriga a novo registo; a resposta 201 faz reenviar todos os `cap`. A seguir a um registo válido, envia os `cap` e as remoções pendentes (tarefa 13).

- [ ] **Step 1: Escrever os testes que falham**

```swift
func intent(configured: Bool = true, primary: Bool = true, instant: Bool = true, callKit: Bool = true,
            token: String? = "aa", env: String = "production",
            reg: XauXatCallWakeState.Registration? = nil, confirmed: Bool = true, now: Date = t0) -> XauXatCallWakeIntent
let reg = XauXatCallWakeState.Registration(token: "aa", environment: "production", at: t0)
check(intent() == .register, "first registration")
check(intent(reg: reg, confirmed: false) == .register, "every launch confirms the registration once")
check(intent(reg: reg) == .none, "confirmed registration is kept")
check(intent(reg: reg, now: t0.addingTimeInterval(7 * 86_400 + 1)) == .register, "refresh after 7 days")
check(intent(token: "bb", reg: reg) == .register, "token change")
check(intent(env: "sandbox", reg: reg) == .register, "environment change")
check(intent(instant: false, reg: reg, confirmed: false) == .forget, "notifications off or periodic")
check(intent(callKit: false, reg: reg, confirmed: false) == .forget, "CallKit off")
check(intent(primary: false, confirmed: false) == .forget, "decoy profile forgets the shared token")
check(intent(instant: false, confirmed: false) == .forget, "a reinstalled app clears what the service may still hold")
check(intent(instant: false) == .none && intent(primary: false) == .none, "forget once per launch and profile")
check(intent(configured: false, confirmed: false) == .none && intent(configured: false, reg: reg) == .none, "unconfigured build does nothing")
check(intent(token: nil, confirmed: false) == .none, "no token yet")
```

- [ ] **Step 2: Correr e confirmar a falha** — `bash scripts/ios/test-call-wake.sh` → erro de compilação
- [ ] **Step 3: Implementar o ficheiro puro, o gestor e as chamadas no `CallController` e no reconciliador**
- [ ] **Step 4: Correr** — `bash scripts/ios/test-call-wake.sh && bash scripts/ios/test-notification-reconciliation.sh` → PASS
- [ ] **Step 5: Compilar a app** pela receita local (artefacto do núcleo com as tarefas 7 e 8) → `BUILD SUCCEEDED`
- [ ] **Step 6: Commit** — `git commit -m "Register the PushKit token with the call wake service"`

### Task 13: Troca de chaves de toque entre contactos

**Files:**
- Modify: `apps/ios/Shared/Model/AppAPITypes.swift` (comando junto à linha 173, `cmdString` 392, `cmdType` 575; evento junto à linha 1181, 1257, 1340)
- Modify: `apps/ios/SimpleX NSE/NSEAPITypes.swift:95-125`
- Modify: `apps/ios/SimpleX NSE/NotificationService.swift:1187` (`receivedMsgNtf`)
- Modify: `apps/ios/Shared/Model/SimpleXAPI.swift` (`processReceivedMsg`: novo caso; `.contactConnected` 3554; `.contactSndReady` 3586; `.contactDeletedByContact` 3548; apagar contacto 2189)
- Modify: `apps/ios/Shared/Model/XauXatCallWakeManager.swift`
- Create: `apps/ios/SimpleXChat/XauXatCallWakePeerKey.swift` (função partilhada entre app e NSE)
- Modify: `scripts/ios/call-wake-tests/main.swift`, `project.pbxproj`

**Interfaces:**
- Consumes: `/_call ring_key @<id> <ringKey>` e o evento `callRingKey` (tarefa 8); `xauXatContactInvitePermissions(_:)`
- Produces:

```swift
// AppAPITypes.swift
case apiSendCallRingKey(contact: Contact, ringKey: String)           // "/_call ring_key @\(contact.apiId) \(ringKey)"
case callRingKey(user: UserRef, contact: Contact, ringKey: String)   // ChatEvent; o mesmo caso em NSEChatEvent

// XauXatCallWakePeerKey.swift
public func xauXatCallWakeStorePeerKey(chatId: String, ringKey: String, callsAllowed: Bool) -> Bool
// false se callsAllowed == false, se a chave não tiver 32 bytes, ou se nada mudou

// XauXatCallWakeManager.swift
func contactReady(_ contact: Contact)            // anuncia a minha chave se shouldAnnounce
func peerKeyStored()                             // envia caps pendentes ao serviço
func contactRemoved(chatId: String)
func announcePending(limit: Int = 20)            // percorre ChatModel.shared.chats; cobre a atualização da app
```

Comportamento:
- **Anunciar:** contacto direto pronto, com `xauXatContactInvitePermissions(contact).calls`, serviço configurado e `shouldAnnounce`. Envia `apiSendCallRingKey` e grava `announcedAt`. Corre em `.contactConnected`, `.contactSndReady` e em `reconcile()` (no máximo 20 contactos por passagem).
- **Receber:** a app e a NSE chamam `xauXatCallWakeStorePeerKey`. A NSE não fala com o serviço e devolve `nil` em `receivedMsgNtf` (sem notificação). A app chama `peerKeyStored()`.
- **Sincronizar com o serviço** (só com registo válido): `POST /v1/cap/add` por cada `incoming` com `registered == false`; `POST /v1/cap/remove` por cada `pendingRemovals`. `404 unknown_registration` chama `state.registrationLost()` e volta a `reconcile()`. `409 cap_limit` pára sem repetir.
- **Remover:** contacto apagado, ou permissão de chamadas retirada (verificada em `reconcile()`), chama `state.removeContact`.

- [ ] **Step 1: Escrever os testes que falham**

```swift
let good = XauXatCallWake.b64url(peerA)
check(xauXatCallWakeStorePeerKey(chatId: "@7", ringKey: good, callsAllowed: true), "valid key is stored")
check(!xauXatCallWakeStorePeerKey(chatId: "@7", ringKey: good, callsAllowed: true), "same key is not stored twice")
check(!xauXatCallWakeStorePeerKey(chatId: "@8", ringKey: good, callsAllowed: false), "contact without call permission is ignored")
check(!xauXatCallWakeStorePeerKey(chatId: "@9", ringKey: "short", callsAllowed: true), "malformed key is ignored")
check(xauXatCallWakeIncoming(cap: XauXatCallWake.id(publicKey: peerA))?.chatId == "@7", "cap resolves to the contact")
```

O binário de teste fornece um armazenamento em memória para `xauXatCallWakeUpdate` (o script compila um substituto do acesso ao Keychain).

- [ ] **Step 2: Correr e confirmar a falha** — `bash scripts/ios/test-call-wake.sh` → erro de compilação
- [ ] **Step 3: Implementar tipos, função partilhada, casos na app e na NSE, e os métodos do gestor**
- [ ] **Step 4: Correr** — `bash scripts/ios/test-call-wake.sh && bash scripts/ios/test-nse-tor.sh && bash scripts/ios/test-home-chat-actions.sh` → PASS
- [ ] **Step 5: Compilar a app** → `BUILD SUCCEEDED`
- [ ] **Step 6: Commit** — `git commit -m "Exchange call wake keys between contacts"`

### Task 14: Gatilho de toque ao ligar

**Files:**
- Modify: `apps/ios/Shared/Model/AppAPITypes.swift:168,387` (`apiSendCallInvitation`)
- Modify: `apps/ios/Shared/Model/SimpleXAPI.swift:2768-2770`
- Modify: `apps/ios/Shared/Model/XauXatCallWakeManager.swift`
- Create: `apps/ios/Shared/Model/XauXatCallWakeRingPolicy.swift` (puro)
- Modify: `scripts/ios/call-wake-tests/main.swift`, `scripts/ios/test-call-signaling.sh` se extrair `apiSendCallInvitation`, `project.pbxproj`

**Interfaces:**
- Consumes: sintaxe `id=<uuid>` (tarefa 7); `XauXatCallWakeRing.signed`; `XauXatCallWakeClient.post`
- Produces:

```swift
case apiSendCallInvitation(contact: Contact, callType: CallType, callUUID: UUID)
// "/_call invite @\(contact.apiId) id=\(callUUID.uuidString.lowercased()) \(encodeJSON(callType))"

enum XauXatCallWakeRingOutcome: Equatable { case done, retry(after: TimeInterval), reannounce }
func xauXatCallWakeRingOutcome(_ result: Result<Void, XauXatCallWakeFailure>, attempt: Int) -> XauXatCallWakeRingOutcome

// XauXatCallWakeManager
func ring(_ contact: Contact, call: UUID)
```

`apiSendCallInvitation(_:_:)` gera `UUID()`, envia o convite e, se o comando teve sucesso e não seguiu pelo `XauXatDirectCallTest`, chama `ring`. `ring` não faz nada sem serviço configurado ou sem chave de saída para o contacto. Nunca mostra erros nem atrasa a chamada.

Regras de `xauXatCallWakeRingOutcome`: sucesso → `.done`; `.status(404, "unknown_cap")` → `.reannounce` (grava `unknownAt`; o anúncio seguinte respeita as 24 h); `.transport` ou `.torUnavailable` na tentativa 0 → `.retry(after: 2)`; tudo o resto, incluindo 400 `stale`, 403, 429, 502 e a tentativa 1 → `.done`.

- [ ] **Step 1: Escrever os testes que falham**

```swift
check(xauXatCallWakeRingOutcome(.success(()), attempt: 0) == .done, "accepted")
check(xauXatCallWakeRingOutcome(.failure(.status(404, "unknown_cap")), attempt: 0) == .reannounce, "peer never registered the key")
check(xauXatCallWakeRingOutcome(.failure(.transport), attempt: 0) == .retry(after: 2), "one retry on transport failure")
check(xauXatCallWakeRingOutcome(.failure(.transport), attempt: 1) == .done, "no second retry")
check(xauXatCallWakeRingOutcome(.failure(.torUnavailable), attempt: 0) == .retry(after: 2), "one retry while Tor settles")
for code in [400, 403, 429, 502] {
    check(xauXatCallWakeRingOutcome(.failure(.status(code, "stale")), attempt: 0) == .done, "service refusals are final")
}
check(xauXatCallWakeRingOutcome(.failure(.notConfigured), attempt: 0) == .done, "unconfigured")
```

E um teste de texto, no estilo de `scripts/ios/test-call-view-identity.py`, que confirma que o `cmdString` do convite contém `id=` seguido do UUID em minúsculas.

- [ ] **Step 2: Correr e confirmar a falha** — `bash scripts/ios/test-call-wake.sh` → erro de compilação
- [ ] **Step 3: Implementar**
- [ ] **Step 4: Correr** — `bash scripts/ios/test-call-wake.sh && bash scripts/ios/test-call-signaling.sh && bash scripts/ios/test-call-setup-feedback.sh` → PASS
- [ ] **Step 5: Compilar a app** → `BUILD SUCCEEDED`
- [ ] **Step 6: Commit** — `git commit -m "Ring the callee through the call wake service when a call starts"`

### Task 15: Tratar o push `voip` recebido

**Files:**
- Create: `apps/ios/SimpleXChat/XauXatCallWakeDisposition.swift` (puro)
- Modify: `apps/ios/Shared/Views/Call/CallController.swift:227-273` (`didReceiveIncomingPushWith`) e novo método privado `reportWakeRing`
- Modify: `scripts/ios/call-wake-tests/main.swift`, `scripts/ios/call-audio-tests/ColdPushTests.swift`, `project.pbxproj`
- Modify: `apps/ios/spec/services/calls.md` (secção "VoIP Push")

**Interfaces:**
- Consumes: `XauXatCallWakeRing`, `xauXatCallWakeIncoming(cap:)`, `prepareChatForPush(_:expires:)`, `reportExpiredCall(update:_:)`, `cxCallUpdate(_:_:_:)`
- Produces:

```swift
public enum XauXatCallWakeDisposition: Equatable {
    case ring(chatId: String, uuid: UUID, expires: Date)
    case expire
}
public func xauXatCallWakeDisposition(payload: [AnyHashable: Any], primaryScope: Bool, chatStopped: Bool,
                                      lookup: (String) -> XauXatCallWakeState.Incoming?,
                                      now: Date) -> XauXatCallWakeDisposition?
// nil: o payload não tem a chave "v" (é o payload local criado pela NSE; segue o código existente)
```

Regras: com chave `v`, o resultado nunca é `nil`. `.ring` exige payload bem formado, `primaryScope`, `!chatStopped`, `cap` conhecido e `verify` verdadeiro; `expires` = `min(Date(ts), now) + 90 s`. Tudo o resto é `.expire`.

No `CallController`:
- `.expire` → `reportExpiredCall` com `localizedCallerName` = `NSLocalizedString("XauXat call", comment: "private callkit banner")`.
- `.ring` → `reportNewIncomingCall(with: uuid, update: cxCallUpdate(chatId, "XauXat call", .audio))`, `pendingPushes[uuid] = expires`, `completion()` dentro do callback, depois `prepareChatForPush(uuid, expires:)`. Erro `callUUIDAlreadyExists` é tratado como sucesso (o caminho NSE chegou primeiro).
- Em `expires`, se `pendingPushes[uuid] == expires` e não há convite com esse `callUUID` em `ChatModel.shared.callInvitations` nem chamada ativa, `provider.reportCall(with: uuid, endedAt: nil, reason: .unanswered)` e remove de `pendingPushes`.

- [ ] **Step 1: Escrever os testes que falham**

```swift
let known: (String) -> XauXatCallWakeState.Incoming? = { $0 == vectors.ring.id ? .init(chatId: "@7", ringKey: ringKey, registered: true) : nil }
let payload: [AnyHashable: Any] = ["v": 1, "cap": vectors.ring.id, "call": vectors.call, "ts": vectors.ts, "sig": vectors.signatures.ring]
let uuid = UUID(uuidString: vectors.call)!
func d(_ p: [AnyHashable: Any] = payload, primary: Bool = true, stopped: Bool = false,
       lookup: @escaping (String) -> XauXatCallWakeState.Incoming? = known, now: Date = at) -> XauXatCallWakeDisposition? {
    xauXatCallWakeDisposition(payload: p, primaryScope: primary, chatStopped: stopped, lookup: lookup, now: now)
}
check(d() == .ring(chatId: "@7", uuid: uuid, expires: at.addingTimeInterval(90)), "valid ring")
check(d(now: at.addingTimeInterval(30)) == .ring(chatId: "@7", uuid: uuid, expires: at.addingTimeInterval(90)), "expiry counts from the caller's timestamp")
check(d(now: at.addingTimeInterval(-30)) == .ring(chatId: "@7", uuid: uuid, expires: at.addingTimeInterval(60)), "a fast caller clock cannot extend the ring")
check(d(primary: false) == .expire, "decoy profile never rings a primary contact")
check(d(stopped: true) == .expire, "stopped chat")
check(d(lookup: { _ in nil }) == .expire, "unknown cap")
check(d(lookup: { _ in .init(chatId: "@7", ringKey: regKey, registered: true) }) == .expire, "signature from another key")
check(d(now: at.addingTimeInterval(121)) == .expire, "late ring")
var forged = payload; forged["call"] = "11111111-1111-4111-8111-111111111111"
check(d(forged) == .expire, "service cannot change the call id")
check(d(["v": 2]) == .expire, "unknown version still reports a call")
check(d(["contactId": "@7", "callUUID": vectors.call, "displayName": "XauXat call", "media": "audio", "callTs": 0.0]) == nil, "NSE payload keeps its own path")
```

Em `ColdPushTests.swift`, quatro casos novos sobre o método real extraído do `CallController`:
1. payload de toque válido → eventos `["reported"]`, `pendingPushes[uuid]` definido, `completion` chamado uma vez;
2. payload com `v` mas `cap` desconhecido → `["reported"]` com outro UUID, `pendingPushes` vazio, `completion` chamado uma vez;
3. toque válido seguido do payload NSE com o mesmo `callUUID` (o `CXProvider` falso devolve `callUUIDAlreadyExists` na segunda vez) → uma única chamada ativa e `pendingPushes[uuid]` mantém-se.
4. relógio avançado até `expires` sem convite → evento `ended:unanswered`.

- [ ] **Step 2: Correr e confirmar a falha** — `bash scripts/ios/test-call-wake.sh` → erro de compilação
- [ ] **Step 3: Implementar a função pura e as alterações no `CallController`**
- [ ] **Step 4: Correr** — `bash scripts/ios/test-call-wake.sh && bash scripts/ios/test-call-signaling.sh && bash scripts/ios/test-incoming-only-recovery.sh` → PASS
- [ ] **Step 5: Compilar a app** → `BUILD SUCCEEDED`
- [ ] **Step 6: Commit** — `git commit -m "Report call wake pushes to CallKit before Tor starts"`

### Task 16: Aviso de privacidade, documentação e aceitação em dispositivo

**Files:**
- Modify: `apps/ios/Shared/Views/XauXatHomeView.swift:3332` (`XauXatNotificationPrivacyNotice`, o aviso usado no onboarding e em `Settings > Notifications`)
- Modify: `apps/ios/en.lproj/Localizable.strings`, `apps/ios/pt.lproj/Localizable.strings`
- Modify: `docs/xauxat/IOS_NOTIFICATION_PRIVACY.md`, `docs/xauxat/IOS_NOTIFICATION_TEST_MATRIX.md`, `docs/xauxat/ios-notification-test-matrix.json`, `docs/xauxat/DECOY_PIN.md`, `PRIVACY.md`
- Modify: `apps/ios/Release.xcconfig` (`XAUXAT_CALL_WAKE_ONION`), `scripts/ios/verify-notification-configuration.py`, `scripts/ios/test-notification-configuration.py`

**Interfaces:**
- Consumes: endereço onion do serviço instalado (tarefa 6)

Texto novo no aviso do modo Instant (só aparece com o serviço configurado):

- EN: `Incoming calls: the XauXat call service receives a separate Apple call token and one random identifier for each contact allowed to call this device. It cannot see who is calling. Apple can see that a call alert reached this device, and when.`
- PT: `Chamadas recebidas: o serviço de chamadas do XauXat recebe um token de chamadas da Apple, distinto do das notificações, e um identificador aleatório por cada contacto autorizado a ligar para este dispositivo. Não consegue ver quem está a ligar. A Apple consegue ver que este dispositivo recebeu um aviso de chamada, e a que horas.`

- [ ] **Step 1: Estender os testes de configuração.** `verify-notification-configuration.py` passa a exigir, com `--require-configured`, um `XAUXAT_CALL_WAKE_ONION` que cumpra `^[a-z2-7]{56}\.onion$`, e confirma que `Info.plist` tem `XauXatCallWakeOnion = $(XAUXAT_CALL_WAKE_ONION)`. `test-notification-configuration.py` ganha os casos vazio, por resolver e malformado.

Run: `python3 scripts/ios/test-notification-configuration.py` → FAIL antes, PASS depois

- [ ] **Step 2: Acrescentar o parágrafo e as traduções.** Run: `python3 scripts/ios/audit-localizations.py && python3 scripts/ios/test-localization-audit.py && bash scripts/ios/test-onboarding-notifications.sh` → PASS
- [ ] **Step 3: Atualizar a documentação** com a fronteira de privacidade do serviço, o comportamento no perfil de disfarce e o que continua fora de âmbito.
- [ ] **Step 4: Instalar o serviço no VPS** pelo `server/call-wake/README.md`, preencher `XAUXAT_CALL_WAKE_ONION` e correr `python3 scripts/ios/verify-notification-configuration.py --require-configured`.
- [ ] **Step 5: Aceitação em dois iPhones com build assinado** (acrescentar estas linhas à matriz):

| Estado do destinatário | Esperado |
|---|---|
| App aberta | Uma chamada CallKit; atende e liga |
| App em segundo plano, ecrã bloqueado | Toca em menos de 5 s; atende e liga depois de o Tor arrancar |
| App terminada | Igual ao anterior |
| Tor bloqueado na rede do destinatário | Toca "XauXat call"; termina sozinha aos 90 s; fica chamada perdida |
| Quem liga desiste aos 3 s | Deixa de tocar quando o `x.call.end` chega, ou aos 90 s sem Tor |
| Notificações em Periodic ou Off | Não toca pelo serviço; registo removido (ver contadores do serviço) |
| Perfil de disfarce ativo | Não toca; se o cancelamento ainda não chegou, chamada de 1 s sem nome |
| Contacto sem permissão de chamadas | Não toca |
| Depois de reinstalar a app | Sem chamadas fantasma; o primeiro arranque pede `forget` |
| Reiniciar o telefone, sem desbloquear | Chamada de 1 s sem nome (Keychain indisponível); registar o comportamento |
| Chamadas nos dois sentidos, sandbox e produção | Ambas funcionam |

- [ ] **Step 6: Commit** — `git commit -m "Disclose and configure the call wake service"`

---

## Ordem e entregas

1. **PR A — Fase 1** (tarefas 1 a 6). Independente do resto. Pode ser instalado sem nenhuma app o usar.
2. **PR B — Fase 2** (tarefas 7 e 8). Compatível com apps antigas: sem `id=` e sem o evento novo tudo fica como hoje.
3. **PR C — Fase 3** (tarefas 9 a 15). Precisa do artefacto do núcleo do PR B. Com `XAUXAT_CALL_WAKE_ONION` vazio não altera o comportamento.
4. **Tarefa 16** fecha: liga o serviço real no build Release e corre a aceitação em dispositivo.
