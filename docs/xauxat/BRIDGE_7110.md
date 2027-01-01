# Ponte iOS para SimpleX Chat 7.1.10

**Estado em 1 de janeiro de 2027.** Trabalho isolado a partir de XauXat `6b2a8d483`. Comparei o código iOS de [7.0.2](https://github.com/simplex-chat/simplex-chat/tree/417b4cc4db73b94a98fed5b3204d9d78ce272c7e/apps/ios) com [7.1.10](https://github.com/simplex-chat/simplex-chat/tree/3d1abbbb916dc742f3fec82fe2901d813be73a40/apps/ios). As verificações foram estáticas. A versão da aplicação a apresentar à Apple continua por compilar e ensaiar.

## Comandos e respostas

- A [gramática do núcleo](../../src/Simplex/Chat/Library/Commands.hs) aceita as formas existentes de `/_start`, `/_get chats`, `/_reject`, `/_address`, `/_short_link_address` e `/_address_settings`. Os novos argumentos são opcionais. A omissão de `service_requests` e `notify` deixa ambos desligados. Mantive os parâmetros existentes da aplicação, da extensão de notificações e da partilha. A política de chaves de endereço fica no núcleo.
- [ChatTypes.swift](../../apps/ios/SimpleXChat/ChatTypes.swift) trata os perfis business, agent e tipos futuros sem perder a etiqueta. Preserva a preferência de apresentação recebida em endereços, grupos e dados de ligações curtas como cadeia opcional. A interface clássica mantém os segmentos de texto quando recebe novos marcadores de formatação. Testar negrito, escapes, blocos e segredos lado a lado. Não há novo renderizador de blocos.
- Entraram as referências de reencaminhamento por ligação de grupo, rejeição de assinatura, convites via grupo, o estado recebido de fim de fila e os novos erros de agente e operador. A leitura da preferência de aceitação automática de convites não ativa essa opção. Confirmar que os cofres partilhados continuam sujeitos às regras próprias de entrada.
- Os ficheiros expirados ou proibidos ficam fora da receção automática. Os limites reais de transmissão, a reação da interface a um pedido manual e o texto apresentado ao utilizador precisam de ensaio. Não foram acrescentadas funções da loja ou de distintivos SimpleX.
- A [extensão de notificações](../../apps/ios/SimpleX%20NSE/NotificationService.swift) associa o envio ao membro intermediário quando indicado e trata duplicados sem substituir uma chamada ou mensagem já selecionada. Validar também chats ocultos, cofres, cancelamentos e a contagem final.

## Operadores e códigos QR

- O núcleo nesta árvore e [AppGroup.swift](../../apps/ios/SimpleXChat/AppGroup.swift) usam a revisão de condições `df5cf8e069c4fc9eb8d1237b3bd65787f0d911a5`. O upstream original de 7.1.10 tinha outra revisão. Manter a comparação exata, a validação de [nomes e domínios](../../src/Simplex/Chat/Operators/Presets.hs) e a aceitação explícita da instalação. Uma divergência deve impedir a ligação. Testar base antiga e instalação limpa. Os erros de excesso de nomes por servidor são reconhecidos sem expor o URI.
- O contrato de `CreatedConnLink` mantém a ligação completa e a curta opcional. A alteração upstream em `QRCode.swift` permite imagens fixas de pré-visualização. Mantive o gerador e os formatos XauXat. Testar endereços antigos e novos, QR completos, curtos, revogados, protegidos, de uso limitado e de grupos com aprovação. Validar a leitura em ambos os sentidos nos formatos nativos compatíveis. Não assumir que os invólucros próprios do XauXat são interpretados pela app oficial.
- Confirmar o tráfego de mensagens através do Tor e a ausência de ligação direta quando a rede de anonimato está indisponível. A autorização de utilização de servidores e a compatibilidade das especificações continuam a exigir a avaliação separada dos operadores.

## Chamadas

- O [núcleo](../../src/Simplex/Chat/Call.hs) negoceia a versão dos meios da chamada. A ponte lê e envia o campo opcional `rtcSession` em `/_call extra`. Um par anterior à versão de chat 22 continua a receber candidatos sem SDP de reinício. O lado que gerou a oferta SDP inicial pode iniciar um reinício ao perder uma ligação estabelecida. A outra parte responde sem criar uma chamada nova. Mantive a recolha contínua, o limite de falha do XauXat e um só consumidor dos candidatos. O reinício aguarda uma tentativa de envio da descrição antes de libertar novos candidatos. Um erro de sinalização ainda pode terminar a chamada.
- Em modo relay, [WebRTCClient.swift](../../apps/ios/Shared/Views/Call/WebRTCClient.swift) filtra candidatos locais e reflexivos e neutraliza endereços relacionados nas descrições e nos candidatos enviados. Os detalhes de oferta, resposta, candidatos e convites deixam de ser apresentados na consola da ponte. Quando o núcleo exige confirmação para uma oferta sem encriptação ponta a ponta, a chamada só prossegue após ação explícita. A versão integrada força relay nos dois sentidos, incluindo em processOffer, e rejeita configurações inválidas. Falta a validação em equipamento.
- O pacote WebRTC desta árvore continua em M110. O cliente oficial usa M156. Verifiquei a integridade do [arquivo M110](https://github.com/simplex-chat/WebRTC/releases/tag/110.0.0) pelo SHA-256 fixado em `scripts/ios/test-call-audio-live.sh`. Os cabeçalhos do simulador declaram `kRTCMediaConstraintsIceRestart`, `configuration`, `iceTransportPolicy` e o estado de oferta local. Confirmar a compilação no SDK resolvido e o comportamento da pilha nativa com as descrições filtradas. Ensaiar iPhone contra iPhone e contra o cliente oficial, com origens invertidas, Wi-Fi e rede móvel, antes e depois do bloqueio de ecrã, silenciamento, recusa de confirmação, fim durante reinício, resposta tardia, troca de perfil e perda do TURN. Verificar os tipos de candidatos selecionados nos dois dispositivos sem guardar endereços, chaves ou SDP. O transporte de voz é distinto das mensagens.

## Validação pendente

A verificação dos documentos de lançamento passou no código-fonte. O confronto das assinaturas, a geração dos dois testes Swift, a análise sintática comparativa e `git diff --check` foram feitos localmente. O analisador mantém as mesmas limitações de sintaxe observadas na base. Nesta máquina não há Swift nem Xcode. Compilar a aplicação, XauXatCore, NSE e SE com o binário do novo núcleo. Executar no macOS os testes abaixo, incluindo os novos casos de privacidade, compatibilidade do JSON, confirmação de chamadas e propagação da sessão de reinício.

```sh
python3 scripts/ios/test-call-ice-recovery.py
python3 scripts/ios/test-call-setup-convergence.py
bash scripts/ios/test-call-signaling.sh
python3 scripts/ios/test-vault-file-alerts.py
python3 scripts/ios/verify-release-documents.py
```

Antes de distribuir, verificar migração sobre uma cópia descartável de uma base XauXat antiga, arranque e desbloqueio, transferência de ficheiros, receção em segundo plano e restauro da cópia original. A aceitação destes testes não demonstra por si só disponibilidade dos serviços nem autorização comercial.
