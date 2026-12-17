# Cadastro de Produtos — Integração ERP RP Info

Aplicação local que sincroniza o cadastro de produtos do ERP (API RP Info) e exibe na tela **Cadastro de Produtos**.

Não precisa instalar nada: o backend é PowerShell 5.1 (nativo do Windows) e a tela é HTML/JS puro.

## Como usar

1. Dê dois cliques em `iniciar.bat` (o navegador abre em http://localhost:8080).
2. Escolha a unidade e clique em **Sincronizar**.
3. Pesquise, filtre, ordene, exporte CSV ou clique num produto para ver o detalhe completo, consultado ao vivo no ERP.

## Configuração (`config.json`)

O `config.json` tem as senhas e não vai para o Git (nem `dados/` e `backups/`). Numa instalação nova, copie `config.example.json` para `config.json` e preencha.

| Chave | Descrição |
|---|---|
| `erp.baseUrl` | Endereço da API do ERP |
| `erp.usuario` / `erp.senha` | Usuário externo da API |
| `servidor.porta` | Porta local da aplicação (padrão 8080) |
| `sincronizacao.paralelismo` | Consultas simultâneas ao ERP durante a sincronização (padrão 8) |

As credenciais ficam só no servidor local; o navegador nunca as recebe.

## Como a sincronização funciona

1. Autentica em `POST /v1.2/auth` e envia o token no header `token` (renovado sozinho quando vence). O token vem em `response.content` até o RP Info 5.0.3 e direto em `response` a partir da 5.0.8.019; o servidor aceita os dois.
2. Pagina `GET /v3.2/produtounidade/listaprodutos/{lastID}/unidade/{CNPJ}/detalhado` para descobrir todos os códigos.
3. Consulta `GET /v3.2/produtounidade/{codigo}/unidade/{CNPJ}/detalhado/estoque` para cada produto, em paralelo.
4. Grava o resultado em `dados/produtos_{CNPJ}.json`, que a tela lê na hora.

Se a consulta de algum produto falhar (mesmo depois de uma nova tentativa), ele fica com os dados da listagem e o motivo é registrado no campo `falhas` do arquivo de cache.

## Prazo Certo (controle de validades)

Dê dois cliques em `prazo-certo.bat` (abre http://localhost:8080/prazo-certo/). Se o servidor já estiver aberto pelo `iniciar.bat`, basta acessar o endereço: as duas telas usam o mesmo servidor.

A sincronização (botão no topo ou tela Sincronização) importa do RP Info os tipos marcados em Configurações:

| Tipo | Rota usada | Observação |
|---|---|---|
| Unidades | `GET /v1.6/unidades` | |
| Departamentos / Grupos | `GET /v1.1/departamentos`, `GET /v1.1/grupos` | Nomeiam departamento e grupo dos produtos |
| Fornecedores | `GET /v1.5/fornecedor/listaFornecedores/lastid/{lastId}` | Paginado |
| Cidades | `GET /v1.2/cidades/{lastID}` | Paginado; não traz CEP |
| Produtos e estoque | `GET /v3.2/produtounidade/listaprodutos/{lastID}/unidade/{CNPJ}/detalhado` | Por loja, só ativos. Pula os departamentos marcados em Configurações > "Departamentos não importados" |
| Embalagem de venda | `GET /v2.0/produto/listaprodutos/{lastCodigo}` | Tabela PRODUTOS (campo `embalagem`/`quantidadeEmbalagem`, ex.: UN). A embalagem da PRODUN (`TipoEmbalagem`, ex.: CX 12) é a de compra e só é usada se o produto não vier na PRODUTOS; fica guardada em `embc`/`qembc` |
| Marcas | `GET /v1.0/produto/marcas` | Não existe no RP Info 5.0.3.029: montadas a partir dos produtos |
| Validades | `GET /v1.0/recmerc/{lastId}?hasValidade=true&unidade={codigo}` | Recebimentos dos últimos `prazoCerto.mesesValidade` meses; define última e penúltima compra |

Cada tabela fica em `dados/pc_*.json` e o histórico em `dados/pc_historico.json`. Uma sincronização completa das 2 lojas leva cerca de 2 a 3 minutos.

Regras de validade:
- produto sem recebimento com validade no período fica "Sem controle";
- produto com estoque zerado ou negativo fica "Sem estoque" e fora dos alertas e valores;
- sem recebimento com validade, a última compra vem do faturamento (`DtUltComp`/`QultComp`), sem validade;
- última e penúltima compra vêm sempre do ERP: auditorias não as alteram;
- a "Origem da validade" (Configurações) escolhe de onde vêm os vencimentos: recebimento do ERP, contagem aprovada no Prazo Certo ou ambos.

Vencimentos por lote:
- na auditoria com "Solicitar data de validade", cada validade/lote lançada é uma coleta (lote opcional); o auditado é a soma das coletas. "Acumular" soma ou substitui só dentro da mesma validade e lote;
- ao concluir (processar) a auditoria, as contagens são aprovadas: o estoque do produto passa a ser o total contado (movimento "Ajuste"), as de produtos com validade substituem os lotes anteriores do produto, e todas entram no histórico de divergências. O lançamento em si não mexe no estoque.
- contagem às cegas no celular: a auditoria não mostra QTDE esperada nem divergência, e produto em auditoria aberta da loja não mostra estoque, valor em estoque nem saldos de lote em nenhuma tela do celular (lista, detalhe, tela inicial, baixa, rebaixa, movimentos). Após o processamento o estoque volta a aparecer. Reaberta e lançada de novo, a contagem precisa de nova aprovação e substitui a anterior no relatório;
- o saldo de cada lote é estimado por FEFO: a queda do estoque após a aprovação baixa primeiro o lote que vence antes; estoque acima dos lotes fica como "sem validade identificada". Recebimentos do ERP posteriores à contagem entram como lotes novos;
- **falta na auditoria**: ao aprovar um item contado abaixo do esperado, a diferença é baixada sozinha como **Perda** (motivo "Divergência de auditoria"). Ex.: esperado 50 para 17/12/2026, auditado 20 → baixa de 30. Nas sincronizações seguintes o produto continua com o estoque contado: o Prazo Certo desconta do estoque do RP Info a diferença da última aprovação (`estoqueErpNaContagem − auditado`) e mantém as validades/lotes contados. A tela mostra "RP Info X · −Y auditoria nº N". O ajuste vale até a próxima auditoria aprovada do produto e só para aprovações feitas a partir desta versão (itens com `baixaAud`). Sobra na aprovação gera movimento "Ajuste" positivo. A mesma regra é aplicada no servidor (`Get-AjustesAuditoria` em `lib/mobile.ps1`) e na web (`aplicarAuditoriasAprovadas`);
- o relatório "Divergências" (tela Auditorias) lista sobras e faltas com totais em R$, valorizadas pelo preço definido em Configurações (preço de compra, custo de compra ou preço de venda), gravado no dia da aprovação. Exporta CSV.

## Prazo Certo mobile

Endereço: http://localhost:8080/prazo-certo/mobile/ (no PC) ou, pelo celular na mesma rede, `http://IP-DO-PC:8080/prazo-certo/mobile/`.

Para o celular acessar, uma única vez:
1. Em `config.json`, `servidor.rede` = `true`.
2. Num prompt **de administrador**:
   `netsh http add urlacl url=http://+:8080/ sddl=D:(A;;GX;;;WD)`
   `netsh advfirewall firewall add rule name="Prazo Certo 8080" dir=in action=allow protocol=TCP localport=8080 profile=private`
3. Reinicie o servidor; ele mostra o endereço para o celular.

Pela rede só respondem o app mobile e as rotas dele (`/api/pc/login`, `/api/pc/m/*`); a versão web e a configuração do ERP continuam acessíveis só no PC.

O que o app faz:
- login com o usuário do Prazo Certo (precisa de "Acesso à versão mobile"); as operações seguem as permissões do cadastro de usuário (consulta de produtos, auditorias, marcar para rebaixa);
- **Consulta de produtos**: escolhe a loja, pesquisa por código (câmera ou digitação; código de barras primeiro, depois código interno) ou descrição; somente leitura, exceto "Marcar para rebaixa" se liberado;
- **Nova auditoria** (botão na tela Auditorias): escolhe a loja e o período de vencimento (Vencidos, Hoje, Até 7/15/30 dias ou datas De/Até), mostra quantos produtos com estoque vencem nele (máximo 1000), e cria a auditoria já em "Contagem" com título, prazo e "Pedir validade e lote". A validade considerada é a menor com saldo, pela mesma "Origem da validade" da web. Rotas `GET /api/pc/m/auditorias/previa` e `POST /api/pc/m/auditorias/nova`;
- **Auditorias**: lista as auditorias abertas do usuário; ao abrir uma "Aguardando contagem" pede o aceite (vira "Contagem"); lança quantidade, validade e lote conforme a regra da auditoria, guardando no aparelho até **Sincronizar**; depois mostra o ✓ verde. Respeita o horário de corte e não mostra a quantidade esperada;
- **Configuração da conexão** (menu): servidores cadastrados, servidor ativo, teste de conexão com tempo limite, exportar/importar (sem senhas).

Câmera: leitura ao vivo exige HTTPS (ou o próprio PC). Pela rede local em HTTP, o botão abre a câmera para fotografar o código, que é lido da foto. O leitor (ZXing) vem de unpkg.com, então o celular precisa de internet na primeira leitura.

Compartilhado entre web e celular, em `dados/` (JSON, até a etapa do banco): `pc_usuarios.json` (senhas com hash PBKDF2), `pc_auditorias.json` (com revisão: se o celular gravou antes, a web recarrega) e `pc_marcacoes.json`.

### Perfis e permissões de usuário

| Perfil | Telas |
|---|---|
| Comercial | Dashboard, Produtos, Movimento, Relatórios, Auditoria, Fornecedores |
| Reposição | Dashboard, Produtos, Movimento, Auditoria |

(Somam-se aos perfis já existentes, como Administrador e Gerente.)

- **Visualização de produtos**: com acesso a Produtos (web) ou à consulta do celular, o cadastro libera as caixas Preço Compra, Custo Compra, Margem, Valor em Estoque e Dados das últimas compras (`verPrecoCompra`, `verCustoCompra`, `verMargem`, `verValorEstoque`, `verUltimasCompras`). Usuários antigos ficam com todas marcadas. No celular o servidor não envia o dado bloqueado. Na web ele só é escondido nas telas e na Val; o navegador ainda recebe os valores.
- **Alterar preço de venda na sugestão** (`alterarPrecoSugestao`): desmarcado, o celular usa o preço de venda atual sem permitir alteração (o servidor confere) e a web mostra a sugestão como "sem sugestão", para o escritório definir o novo preço.

Motivos de rebaixe incluídos: **Ponta de Estoque** e **Saldão**.

Tela Movimento: filtros por Loja, Departamento, Grupo e Marca. Tela inicial: o card **Salvos** abre a lista dos produtos com rebaixe no mês (com atalho para o relatório).

Ainda locais (sem banco de dados): motivos. Movimentos ficam em `pc_movimentos.json`, e o estoque e os lotes ajustados por auditoria são recalculados a partir de `pc_auditorias.json`. Os envios de marcação e auditoria ao RP Info só são registrados na tela, sem gravar nada no ERP.

## Rebaixe → pendência de estoque no RP Info

Cada rebaixe (tela Movimento > Rebaixe, ou pela Val) é gravado em `dados/pc_rebaixes.json` e enviado ao ERP (`lib/rebaixe.ps1`):
- `POST /v1.4/pendest/incluir` (no ERP 5.0.3.029 a v1.5 e a v1.6 davam 404; a partir da 5.0.8.019 elas existem, mas a v1.4 continua em uso) com documento PES **8420** ("Pendência De Produtos - Data Curta"), pendência **400**, tipo `OU`, unidade de origem e de destino iguais à loja aberta, sem entidade e sem espécie. Cada produto vai com a quantidade (`quantidadeUnitaria`), o **novo preço** (`valor`) e a validade (`dataValidade`);
- o documento tem os comportamentos SR e SX: a validade é obrigatória e não pode ser anterior a hoje. Se um item tiver data inválida, o ERP recusa o lançamento inteiro. Por isso o formulário tem a coluna Validade, já preenchida com o lote que vence primeiro;
- o ERP devolve um recibo e o servidor consulta `GET /v1.0/pendest/recibo/{recibo}` até receber o número da transação;
- situação no RP Info: **Enviado** (com a transação), **Processando** ou **Não entrou** (com a mensagem do ERP). O painel "Rebaixes no RP Info", na tela Movimento, lista os que não entraram, com o botão **Reenviar**. O reenvio consulta o recibo anterior antes de incluir de novo, para não duplicar a pendência;
- **por unidade** (tela Unidades > editar > "RP Info — envio de rebaixes"): endereço do RP Services, documento PES e código da pendência, com botão **Testar conexão**. Fica em `dados/pc_unidades_erp.json`. Campo em branco usa o padrão. O endereço e o documento/pendência usados ficam gravados em cada rebaixe (aparecem em Detalhes). Usuário e senha da API são os de Configurações, iguais para todas as unidades;
- padrão: endereço de Configurações (`erp.baseUrl`), documento 8420 e pendência 400, trocáveis em `config.json`: `"prazoCerto": { "rebaixe": { "documento": "8420", "codigoPendencia": "400", "tipoPendencia": "OU", "versao": "v1.4" } }`.

## Perdas automáticas e Relatórios

- **Vencidos: considerar até** (Configurações, padrão 60 dias): produto com estoque vencido há mais dias do que isso é baixado automaticamente como **perda** (vencido sem tratamento). A baixa é só no Prazo Certo: o estoque do RP Info não muda. A chave `unidade|produto|validade` fica gravada, e o produto não volta aos vencidos enquanto a validade for a mesma (estoque residual de quando a loja não controlava validade). Reduzir o número de dias baixa mais produtos; aumentar não traz de volta os já baixados.
- Os movimentos (baixas, rebaixes, ajustes e perdas automáticas) ficam em `dados/pc_movimentos.json` (`lib/movimentos.ps1`, `GET/POST /api/pc/movimentos`). Antes ficavam só na memória do navegador.
- Tela inicial: **Perdas** = baixados automaticamente no mês; **Salvos** = itens com rebaixe no mês; **Vencidos** = vencidos dentro do prazo configurado.
- Aba **Relatórios** (Administrador e Gerente), por unidade e período, com exportação CSV:

| Relatório | O que entra |
|---|---|
| Perdas | Baixados automaticamente no período (vencidos sem tratamento) |
| Vencidos | Venceram no período e continuam em estoque (dentro do prazo configurado) |
| Salvos | Itens com rebaixe no período: preço anterior, novo preço, desconto e situação no RP Info |
| Baixados | Itens que só sofreram baixa (tela Movimento) no período |
| Resgatar | Vencem entre hoje e o fim do período e ainda podem ser rebaixados |

### Base de valor (definida pela direção da empresa)

Em Configurações > Faixas de validade:

- **Valor das perdas e vencidos**: preço de venda (padrão), custo de compra ou preço de compra. Vale para os cards Perdas e Resgatar, as faixas de validade da tela inicial, os gráficos de movimento e os relatórios Perdas, Vencidos, Baixados e Resgatar.
- **Valor dos salvos**: valor recuperado (qtde × novo preço, padrão), valor original (qtde × preço anterior), desconto concedido (qtde × diferença) ou custo protegido (qtde × custo de compra). Vale para o card e o relatório Salvos.

Cada movimento grava preço de venda, custo e preço de compra, e cada item de rebaixe grava o custo. Por isso, mudar a base recalcula também os meses anteriores. Registros gravados antes disso usam o custo atual do produto. As preferências ficam em `preferencias.valorPerdas` e `preferencias.valorSalvos`.

## Sugestão de rebaixe (celular → web → RP Info)

1. **Celular, opção "Sugestão Rebaixe"**: o operador ou o gerente escolhe a loja, lê o código de barras com a câmera (ou digita o código de barras ou o código interno) e informa quantidade, validade, lote e valor sugerido para venda. A validade vem preenchida com a da última compra, quando existe. A sugestão fica como rascunho no aparelho (funciona sem rede) até "Enviar sugestão".
2. **Web, Movimento → "Sugestões de rebaixe"**: o botão mostra quantas estão pendentes nas lojas do usuário. Em "Analisar", cada produto pode ser rebaixado ou não, com quantidade, validade e preço livres (os da loja vêm preenchidos). Com ao menos um produto marcado, o rebaixe é gravado e enviado ao RP Info pelo mesmo caminho do Rebaixe (`New-Rebaixe` em `lib/rebaixe.ps1`), com o número da sugestão no registro. Sem nenhum marcado, a sugestão fica Recusada. Uma resposta opcional aparece para a loja.
3. **Celular**: a loja acompanha a situação (Aguardando, Atendida, Não rebaixada) e o que foi rebaixado de cada produto.

- Permissão "Sugestão de rebaixe" no cadastro do usuário (Aplicativo mobile). Usuários cadastrados antes valem pelo "Acesso à versão mobile". Quem tem só essa permissão também pesquisa produto no celular.
- Dados em `dados/pc_sugestoes.json` (`lib/sugestoes.ps1`). Rotas: `GET/POST /api/pc/m/sugestoes` (celular, reenviar o mesmo rascunho não duplica), `GET /api/pc/sugestoes` e `POST /api/pc/sugestoes/{id}/resolver` (web; uma sugestão já resolvida devolve 409, o que impede rebaixar duas vezes).

## Val: assistente de IA

Botão "Pergunte pra Val" no canto da versão web e balão "A Val te avisa" ao entrar (produtos para resgatar, vencidos, auditorias atrasadas, calculados sem IA).

- Usa a API da Anthropic (Claude). Em Configurações > "Val: assistente de IA": chave da API (fica só no `config.json`, chave `ia`), modelo (Opus 5.5 padrão, Sonnet 5.5 ou Haiku 5.5), pesquisa na internet e raio em km. Sem chave, a Val fica desligada.
- A conversa fica no navegador. O servidor (`lib/val.ps1`) guarda a chave, monta a requisição (instruções da Val, ferramentas, pesquisa na internet com a cidade/UF da loja) e chama a API em segundo plano (`POST /api/pc/val` devolve um id; `GET /api/pc/val/{id}` traz a resposta), para o sistema não travar.
- Ferramentas executadas no navegador com os dados carregados: buscar produtos, detalhe do produto, resumo de validades, listar auditorias, motivos de rebaixe, criar rebaixe, criar auditoria, sincronizar e abrir telas. Criar rebaixe, criar auditoria e sincronizar mostram um cartão na conversa e só acontecem no clique em **Confirmar**. As permissões do perfil e a contagem às cegas valem também para a Val.
- Preço da concorrência: a Val confirma o produto no cadastro, pede a confirmação do usuário e pesquisa sites e encartes de supermercados e atacados da cidade da loja e vizinhas dentro do raio, mostrando tabela com preço, condição e fonte. O raio é uma orientação para a pesquisa (localização aproximada da loja), não um filtro geográfico exato.
- Custo: cobrado pela Anthropic por volume de texto; conversas com pesquisa na internet custam mais. A Val só grava no ERP os rebaixes que o usuário confirmar (ver "Rebaixe → pendência de estoque no RP Info").

## Estrutura

```
server.ps1              servidor HTTP + API local
lib/erp.ps1             cliente da API do ERP (auth, token, chamadas)
lib/sincronizacao.ps1   rotina de sincronização (roda em segundo plano)
lib/prazocerto.ps1      sincronização das tabelas do Prazo Certo
public/                 tela Cadastro de Produtos (index.html, styles.css, app.js)
public/prazo-certo/     tela do Prazo Certo
dados/                  cache local por unidade (gerado na sincronização)
```

## API local

| Rota | Descrição |
|---|---|
| `GET /api/unidades` | Unidades cadastradas no ERP |
| `GET /api/produtos?cnpj=` | Produtos da última sincronização |
| `POST /api/sincronizar?cnpj=` | Inicia a sincronização |
| `GET /api/sincronizar/status` | Andamento da sincronização |
| `GET /api/produto/{codigo}?cnpj=` | Detalhe ao vivo do produto no ERP |
