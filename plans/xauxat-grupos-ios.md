# Grupos no iPhone

## Integração

1. Em Conversas, o botão **+** abre a folha de novas conversas. A opção **Criar grupo** abre o formulário existente `AddGroupView`. A seta de voltar conserva o menu até o utilizador criar o grupo.
2. O formulário chama `apiNewGroup`, adiciona o grupo ao modelo de conversas e apresenta a escolha de membros ou, no modo incógnito, a ligação do grupo. Ao concluir, abre a conversa. A criação já ocorreu quando aparece o passo de convites. Sair nesse passo mantém o grupo.
3. **Grupos** fica entre **Conversas** e **Contactos**. É uma vista filtrada do modelo de conversas. Mantém também os grupos na lista geral, usando a mesma ordem, os mesmos indicadores e as mesmas regras de autenticação. Exclui cofres, contactos, grupos apagados ou ocultos, canais e vistas secundárias de apoio ou denúncias.
4. A pesquisa por nome é independente em cada separador. A criação e a leitura de QR continuam a usar os fluxos existentes. A proteção por PIN do QR pode ser integrada em separado no ecrã da ligação.

## Validação antes de distribuir

- Em macOS, executar `bash scripts/ios/test-home-chat-actions.sh`. O cenário `groups-only` exercita a lista com contactos, cofre, grupo oculto, canal, denúncias e um grupo visível.
- Testar num iPhone pequeno e com VoiceOver a posição do separador, o nome do botão **+**, a indicação da seleção e o retorno ao menu. Verificar os textos em português e inglês.
- Em dois iPhones, criar grupos com e sem incógnito, concluir um convite, receber e responder por Tor e comparar a ordem e os não lidos em Conversas e Grupos. Cancelar antes da criação e depois de criar para confirmar os dois estados.
- Confirmar que ocultar um grupo o remove da pesquisa nos dois separadores, que abrir um grupo bloqueado exige autenticação e que mudar de perfil não expõe o grupo anterior.
