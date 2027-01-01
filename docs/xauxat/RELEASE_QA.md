# XauXat iOS 0.0.1 · Verificação da build candidata

**Estado inicial — pendente.** Esta matriz não atesta compatibilidade nem autoriza publicação. Repetir na revisão exata do arquivo a distribuir. Registar o SHA, a versão e o número da build. Uma execução anterior ou uma publicação no TestFlight não valida outra revisão.

## Evidência e regressões a reproduzir

| Execução anterior | Observação | Verificação na candidata |
|---|---|---|
| [383 · 4985152 · cabeçalho](https://github.com/eXsoria/XauXat/actions/runs/52950497859/job/164038489386) e [main após #338 · 8d26303 · cabeçalho](https://github.com/eXsoria/XauXat/actions/runs/53016850062/job/164160037510) | Em ambas, `testLightAppearanceAndScrolling` e `testPortugueseTextAtTheLargestSizesStaysClearOfTheHeader` esperavam «A ligar ao Tor…». A tradução PT diz «A ligar ao Tor». | Confirmar igualdade exata com a tradução e manter as provas de geometria, deslocamento e texto grande. |
| [#338 · captura](https://github.com/eXsoria/XauXat/actions/runs/53016850062/job/164160037769) | O arranque do XCTest excedeu o tempo de espera por AX. Nenhum caso chegou a correr. | Repetir uma única vez num simulador novo se a inicialização de acessibilidade falhar antes do primeiro caso. Inspecionar `first-attempt-*` e ambos os resultados quando existirem. Exigir testes executados com sucesso. |
| [#338 · navegação](https://github.com/eXsoria/XauXat/actions/runs/53016850062/job/164160037400) | Após a falha inicial de AX, o gesto de eliminar a conversa ativa não revelou a ação a tempo. Seguiram-se bloqueios ao obter a hierarquia de Notas e ao terminar a app no caso de pesquisa. A causa permanece por confirmar. | Correr a suite toda duas vezes em simuladores novos. Inspecionar `actions-not-revealed` se falhar. Confirmar remoção da conversa mantendo o contacto, as cinco páginas e exclusão de grupos e cofres antes e durante a pesquisa. |

Verificações locais em Windows durante a preparação — leitura do YAML, sintaxe Bash, geração dos três projetos e análise sintática das alterações Swift. Cinco cenários com comandos simulados verificaram sucesso, erro de compilação, falha após início de um caso, recuperação de AX e dois erros AX seguidos. Só os dois últimos repetiram. Não houve compilação Swift nem execução iOS local.

## Comandos na raiz do checkout

Num Mac com Xcode, Python 3 e runtime de iPhone Pro instalados, executar em Bash. Usar uma pasta nova por execução e conservar a saída mesmo quando um comando falha.

```bash
set -euo pipefail
proof="$(mktemp -d)"
echo "$proof"
git rev-parse HEAD | tee "$proof/revision.txt"
xcodebuild -version | tee "$proof/xcode.txt"
python3 scripts/ios/test-network-agreement.py
python3 scripts/ios/verify-release-documents.py
python3 scripts/ios/test-storekit.py
swiftc -swift-version 5 -typecheck scripts/ios/verify-onboarding-screenshot.swift
CONNECTION_BANNER_TEST_OUTPUT="$proof/banner" bash scripts/ios/test-connection-banner.sh
CAPTURE_SHIELD_TEST_OUTPUT="$proof/shield" bash scripts/ios/test-capture-shield.sh
for pass in 1 2; do
  HOME_CHAT_TEST_OUTPUT="$proof/home-$pass" bash scripts/ios/test-home-chat-actions.sh
done
bash scripts/ios/test-incoming-only-recovery.sh
bash scripts/ios/test-tor-recovery.sh
```

Na mesma revisão, exigir também o job do simulador de [xauxat-ios.yml](../../.github/workflows/xauxat-ios.yml). Num dispositivo novo em inglês, o processo tem de sobreviver 60 segundos. A captura deve mostrar o aviso do escudo e ocultar a interface. O teste `InstalledAppTests.testFreshInstallRequiresNetworkAgreement` abre a app instalada pelo identificador real, lê o texto local dos operadores, verifica as quatro combinações dos interruptores, recusa, revê e reinicia. Não aceita termos pela pessoa nem prova ausência de tráfego. Guardar o PNG, o log de arranque, `InstalledApp.log` e `InstalledApp.xcresult`. Confirmar que o teste correu e passou. Zero testes, falhas ou casos ignorados ficam pendentes.

## Matriz em dispositivos reais

Usar apenas perfis e conteúdo sintéticos. Preparar A com a candidata limpa, B com dados de teste da 383 e atualização sem desinstalar, C com SimpleX Chat oficial iOS e D com SimpleX Chat oficial Android. Registar versões exatas, modelos, sistema operativo, idioma e rede. Incluir um iPhone com a versão mínima suportada e outro com a versão mais recente suportada. Usar Wi-Fi e dados móveis. Para cada caso de interoperabilidade executar A→B, B→A, A→C, C→A, A→D e D→A. O primeiro lado inicia a ação e o outro responde. Registar separadamente cada direção e limitação encontrada.

| ID | Ação | Critério de passagem |
|---|---|---|
| 01 | A e B em modo de avião. Abrir antes da escolha, ler termos dos dois operadores, privacidade e termos da app em PT e EN. Voltar à rede, recusar, reabrir, receber notificação de teste e tentar partilhar de outra app. | Os textos locais abrem. Sem aceitação não há sessão de chat, envio nem descarregamento pelas extensões. Inspecionar o tráfego de teste e eventos locais para confirmar. Distinguir ligações do sistema das da app. Em B, preservar o histórico. |
| 02 | Confirmar só idade, só termos, ambas as opções e aceitar conscientemente no dispositivo de teste. Concluir o onboarding, reiniciar e verificar B. Numa variante de teste repetir com revisão da política alterada e com o ficheiro ausente. | Só ambas permitem aceitar. O registo válido sobrevive ao arranque. Uma política diferente volta a pedir escolha. Sem texto válido não é possível aceitar. Em B, conferir perfil, contactos, grupos, ficheiros, PIN e desbloqueio. |
| 03 | Em cada direção criar um convite de utilização única por QR e outro por ligação. Trocar textos numerados, acentos e emoji, responder e tentar reutilizar o convite. | Uma ligação por convite, mensagem e resposta legíveis uma vez, sem contacto duplicado. Testar também servidor sem endereço onion. Confirmar erro seguro quando incompatível e ausência de ligação direta de mensagens fora do Tor. |
| 04 | Trocar imagem, voz e ficheiro sintético de 1 MiB. Comparar SHA-256 do ficheiro original e recebido. Interromper e retomar a transferência. | Conteúdo abre no destino, áudio reproduzível e hash idêntico para o ficheiro. Registar o caminho observado dos relés SMP e XFTP. Não aceitar uma transferência direta por falha do Tor. |
| 05 | Criar grupo, convidar os outros clientes, enviar texto, responder, alterar papel e sair. Experimentar uma funcionalidade exclusiva do XauXat com cliente oficial. | O grupo normal funciona entre clientes. O papel é respeitado e quem saiu deixa de receber novas mensagens. Funcionalidades exclusivas não expõem texto protegido nem bloqueiam a conversa. Documentar limitações sem atribuir suporte ao cliente oficial. |
| 06 | Suspender o destinatário sem o encerrar à força. Enviar três mensagens numeradas sem resposta. Simular perda breve do gateway Wi-Fi, trocar para dados móveis, recuperar Wi-Fi e abrir a app. Repetir com notificações autorizadas e recusadas. | Receção sem envio pelo destinatário, sem duplicação após reconexão. Medir tempos até entrega, aviso e abertura. Aplicar também a [matriz de notificações](IOS_NOTIFICATION_TEST_MATRIX.md), incluindo conteúdo oculto e extensão. |
| 07 | Iniciar uma chamada de áudio em cada direção, aceitar, alternar rede, desligar. Repetir recusando microfone e rejeitando a chamada. | Confirmar áudio bidirecional e fim nos dois lados. Verificar o transporte por relé com diagnóstico de teste. Avaliar chamadas separadamente das mensagens via Tor. Sem gravação depois de desligar. |
| 08 | Em A e B repetir navegação, pesquisa, deslizar e apagar conversa ativa. Testar VoiceOver, texto máximo, claro/escuro e rotação. Capturar e gravar ecrã, bloquear e reabrir. | Botões acessíveis, sem sobreposição do cabeçalho nem perda do contacto. Capturas, gravação e seletor de apps não revelam dados privados. Após a gravação a interação recupera. |
| 09 | Receber conteúdo sintético indesejado, bloquear contacto, testar denúncia, remover membro e verificar contacto de suporte. | Ações acessíveis e eficazes no âmbito anunciado. Conferir os dados propostos para envio e cancelar sem transmitir a denúncia. Usar destino de teste autorizado para validar a entrega. |
| 10 | Em Xcode usar [Plus.storekit](../../apps/ios/Tests%20iOS/Plus.storekit). Repetir em sandbox Apple com produto configurado, incluindo cancelar, pendente, compra, renovação, expiração, reembolso, restauro noutro dispositivo e perda de rede. | Conferir preço e período da loja e acesso a termos, privacidade, gestão e restauro. Verificar o estado Plus em cada transição e após reinício. Sem desbloqueio pendente ou transação inválida. Sem perda de histórico ao perder Plus. Nunca usar pagamentos reais nesta prova. |
| 11 | Abrir Sobre na build assinada. Verificar licença, avisos e origem num navegador sem sessão. Confirmar contactos, identidade do editor e ligações públicas da ficha da loja. | A origem corresponde ao SHA arquivado e é acessível. Não existem campos provisórios nem contactos ou ligações inválidos. |
| 12 | Sem Plus, abrir Definições → Identidades e apagar o único perfil de teste. Repetir com perfil secundário, perfil oculto, PIN e subscrição, escolhendo separadamente eliminação local e remoção das ligações. | A criação adicional exige Plus. Gerir e apagar continuam acessíveis gratuitamente com a autenticação devida. Verificar o regresso ao arranque, dados, anexos, filas, chaves e registos de notificações. Confirmar que apagar não cancela a subscrição. Testar falha de ligação e não presumir a eliminação remota. |
| 13 | Atualizar da 383 com pré-visualizações antes ativadas. Colar um URL de teste controlado, recusar, enviar e testar também Partilhar. Ativar explicitamente, repetir e desligar. | Nenhum pedido de metadados antes da nova escolha ou após recusa. Confirmar destino e IP observado apenas no domínio de teste. Nenhum pedido inicial de pré-visualização para endereços onion ou domínios excluídos. Distinguir abrir no navegador de criar a pré-visualização. |
| 14 | Sem Plus, em Privacidade e segurança, alternar a desfocagem e a transferência automática. Receber imagem, vídeo e voz sintéticos. Verificar conversas, grupos e canais após reinício, com texto ampliado e VoiceOver. | Os controlos são acessíveis. Verificar a revelação por toque e a diferença entre miniatura incorporada e transferência do ficheiro. Documentar conteúdo não abrangido. Não considerar a desfocagem como prova de filtragem antes da publicação. |
| 15 | Criar grupos de teste em laboratório, comparar os dois planos, a contagem do administrador, convites pendentes e importação de grupos maiores. | A 100 lugares ocupados, impedir nova admissão no fluxo controlado pela app, sem expulsões nem promessa de limite global. Testar duas aprovações concorrentes, outro administrador, falha parcial e revogação. Não gerar cargas de teste em servidores públicos. |
| 16 | Testar chamada recebida e efetuada com preferência anterior de ligação direta, servidores de teste controlados e nova negociação após mudança de rede. Repetir com ICE inválido, só STUN, host indisponível e reposição explícita. | Confirmar apenas candidatos de retransmissão locais. Uma lista inválida impede a chamada e não recorre aos predefinidos. Confirmar ausência de credenciais na exportação de preferências. |
| 17 | Abrir termos e política antes da decisão de rede e no Plus. Guardar os textos e comparar com os bytes publicados. Repetir com configuração comercial em que a isenção parcial é aplicável e sem ela. | A informação exigida aparece antes da contratação nos dois idiomas. A cópia continua legível após atualizar a app. Verificar separadamente prova de entrega e conteúdo do recibo comercial. |

## Registo por execução

Duplicar a linha por caso, direção e cenário. Guardar provas expurgadas em local de acesso restrito. Nunca anexar PINs, convites utilizáveis, chaves, recibos, tokens, identificadores pessoais ou conversas reais.

| UTC | SHA e build | Caso e direção | Dispositivos, versões e rede | Esperado e observado | Resultado | Responsável e prova |
|---|---|---|---|---|---|---|
| — | — | — | — | — | Pendente | — |

Antes de submeter, exigir aprovação de todos os casos aplicáveis e dos jobs da revisão candidata. Registar qualquer incompatibilidade, corrigir ou retirar a alegação afetada e repetir os casos relevantes. Uma falha de privacidade, perda de dados, pagamento incorreto ou ausência de evidência bloqueia a recomendação de lançamento.
