# Preparar a edição comercial portuguesa do XauXat

Python 3.10+ sem dependências externas. Executar na raiz de uma cópia de trabalho limpa com os quatro textos originais em docs/xauxat/legal. A ferramenta não envia dados, não configura o App Store Connect e não publica o site. O exemplo vazio só permite pré-visualização. Guardar o JSON preenchido e todas as provas fora do repositório, com acesso restrito, fora da pasta a alojar.

## 1. Configuração única

Copiar [example.json](example.json) para uma pasta privada. Manter as chaves e os tipos, inclusive os campos vazios. Cada texto bilingue deve ser uma frase ou parágrafo completo em PT-PT e EN. A ferramenta não traduz. Usar UTF-8. Não escrever dados de clientes nem segredos nos campos públicos.

| Campo | Como preencher |
|---|---|
| legal_name, nipc, registry, address, phone | Denominação completa, nove algarismos do NIPC, conservatória e referência do registo, sede completa, telefone internacional com + e algarismos. |
| support_email, privacy_email, abuse_email, dpo_email | Caixas monitorizadas e acessíveis sem app. Deixar dpo_email vazio apenas se o parecer de privacidade o justificar. |
| date, version | Data de vigência AAAA-MM-DD e versão documental iniciada por algarismo. Coordenar a versão de aceitação na app. |
| base_url | Raiz HTTPS de alojamento controlada pela sociedade, sem parâmetros nem fragmentos. Os caminhos relativos permitem alojar numa subpasta. |
| apple_provider, apple_role | Entidade contratante Apple no território, funções na venda, faturação e tratamento de dados, conforme contratos validados. |
| ral_name, ral_url, ral_scope, lre_url | Entidade ou lista aplicável, site, competência territorial e material, adesão ou vinculação e ligação oficial ao Livro de Reclamações Eletrónico. Verificar aplicabilidade antes de gerar. O modelo pressupõe divulgação de ambos. |
| article_110 | Usar `micro` só com prova da dimensão, âmbito da oferta e aplicação do [artigo 110.º da LCE](https://diariodarepublica.pt/dr/legislacao-consolidada/lei/2022-187527517-187528573). Usar `not_applicable` quando a isenção não se aplicar. Neste caso verificar e fornecer separadamente o resumo contratual e a restante informação obrigatória, quando devidos. |
| notifications | Ciclo do registo, expiração, subscrições e ocorrências NTF após desligar ou perder acesso. Rever coerência com a descrição do limite por substituição. |
| support_retention | Prazos de mensagens, identificação e contactos, pedidos, anexos, denúncias e cópias, incluindo limitações da eliminação. Este texto substitui o parágrafo histórico. |
| logs_retention, other_retention | Prazos e critérios por finalidade para registos técnicos e restantes dados, incluindo exercício de direitos, fiscalidade, incidentes e exceções legais. |
| recipients, transfers, safeguards | Prestadores, papéis, categorias, países de alojamento e acesso remoto, mecanismos concretos por destino e forma de obter cópia das garantias. Se não existir transferência, explicitar o perímetro demonstrado. Distinguir operadores independentes e servidores dos contactos. |

Em `proof` usar o caminho relativo do comprovativo privado e o respetivo SHA-256 em minúsculas. Cada tema pode referenciar um dossier consolidado. Cobrir constituição, testes de contacto, contratos Apple, consumo, avaliação setorial, conservação e restauro, transferências, [privacidade](../privacy-ops/README.md) e revisão jurídica. As provas podem ser obtidas e arquivadas antes da aprovação final. A ferramenta verifica presença e integridade, não a veracidade dos documentos, a autoridade do aprovador ou a conformidade jurídica. O digest não é uma assinatura. Registar o aceite assinado num processo de aprovação independente.

## 2. Revisão e geração

Exemplo em PowerShell. Definir a variável de ambiente XAUXAT_COMPANY_DIR como a pasta privada com config.json. Cada saída tem de ser uma pasta nova. Para experimentar sem dados reais começar com uma cópia do exemplo vazio.

```powershell
$cfg = Join-Path $env:XAUXAT_COMPANY_DIR 'config.json'
$tool = 'scripts/ios/prepare-company-release.py'
python -B scripts/ios/test-company-release.py
python -B $tool preview $cfg --out (Join-Path $env:XAUXAT_COMPANY_DIR 'rascunho-1')
Get-FileHash -Algorithm SHA256 -LiteralPath (Join-Path $env:XAUXAT_COMPANY_DIR 'prova.pdf')
```

A pré-visualização identifica valores vazios e marca todas as páginas e TXT como não publicáveis. Não serve para validar o preenchimento. Depois de preencher todos os campos e provas, repetir preview para outra pasta, rever os dois idiomas e registar o digest impresso. Este identifica o conteúdo comercial sem marcas de rascunho e a configuração, excluindo o bloco approval. Em approval, o aprovador regista approved como true, by com a identificação interna, date com data do aceite e digest com o valor revisto. Qualquer alteração aos textos ou aos dados abrangidos requer nova revisão.

```powershell
python -B $tool release $cfg --out (Join-Path $env:XAUXAT_COMPANY_DIR 'site-aprovado')
```

Apenas o conteúdo de site-aprovado é candidato a alojamento. Servir index.html e document.txt em UTF-8. Os caminhos estáveis são `pt/terms/`, `pt/privacy/`, `pt/support/` e equivalentes em `en/`. O TXT descarregável de cada página jurídica coincide byte a byte com o que será aplicado. Confirmar HTTPS, encaminhamento de diretórios, acessibilidade, contactos e ambos os idiomas antes de inserir as URLs na loja. Conservar uma cópia imutável de cada versão entregue. Uma página alterável não garante por si só suporte duradouro.

## 3. Aplicação deliberada

Executar apenas na cópia de lançamento, depois de guardar a revisão de origem. O comando seguinte substitui **somente os quatro ficheiros de texto**. Não repetir sobre textos já personalizados. Para uma versão posterior, recomeçar dos modelos originais revistos e preservados separadamente. Se uma escrita for interrompida, comparar todos os ficheiros e recuperar a base antes de repetir.

```powershell
$hash = (Get-Content -Raw -Encoding UTF8 $cfg | ConvertFrom-Json).approval.digest
python -B $tool apply $cfg --confirm $hash
git diff -- docs/xauxat/legal
```

O gerador interrompe a operação se os pontos de inserção dos modelos mudarem. Rever a integração antes de os atualizar. Na hipótese micro, destacar o primeiro parágrafo de Terms em cada idioma antes da aceitação. A primeira linha corresponde exatamente a `AVISO IMPORTANTE · ARTIGO 110.º` ou `IMPORTANT NOTICE · ARTICLE 110`. O texto e a data com versão seguem em linhas distintas. Duas quebras de linha delimitam o fim do aviso. Assegurar entrega guardável e testar a leitura sem rede e com VoiceOver. Confirmar os quatro ficheiros no IPA e a revisão de código publicada, sem incluir provas, configuração ou rascunhos no pacote.
