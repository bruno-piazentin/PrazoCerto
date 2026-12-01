# Rebaixes do Prazo Certo. Cada rebaixe fica gravado em dados\pc_rebaixes.json e e enviado ao ERP como
# pendencia de estoque (POST /v1.4/pendest/incluir).
# Versao v1.4: o ERP 5.0.3.029 responde 404 no POST da v1.5 e da v1.6 (a documentacao online e de versao mais nova).
#
# Configuracao por unidade (tela Unidades, gravada em dados\pc_unidades_erp.json): endereco do RP Services,
# documento PES e codigo da pendencia. O que ficar em branco usa o padrao: endereco de Configuracoes (config.json erp.baseUrl),
# documento 8420 "Pendencia De Produtos - Data Curta" e pendencia 400 (padroes trocaveis em config.json prazoCerto.rebaixe).
# Usuario e senha da API sao os mesmos para todas as unidades.
#
#   GET  /api/pc/rebaixes              lista dos rebaixes (mais recentes primeiro)
#   POST /api/pc/rebaixes              { unidade, motivo, usuario, itens: [{ cod, desc, un, q, preco, precoAnt, custo, validade }] }
#                                      grava e envia; devolve { rebaixe } com o status do envio
#   POST /api/pc/rebaixes/reenviar     { id } tenta de novo um rebaixe que nao entrou no ERP
#   GET  /api/pc/rebaixes/{id}/erp     o que o ERP gravou para o rebaixe
#   GET  /api/pc/unidades-erp          { padrao, unidades: { '001': { baseUrl, documento, codigoPendencia } } }
#   POST /api/pc/unidades-erp          { unidade, baseUrl, documento, codigoPendencia } (vazio = padrao)
#   POST /api/pc/unidades-erp/testar   { baseUrl } testa a autenticacao nesse endereco
#
# Status do envio:
#   processando  o ERP devolveu recibo, mas ainda nao informou a transacao (reenviar so consulta o recibo)
#   enviado      transacao gerada no ERP
#   erro         o ERP recusou ou houve falha de comunicacao (mensagem em "erro")
#
# O ERP processa a inclusao em segundo plano: o POST devolve um recibo e GET /v1.0/pendest/recibo/{recibo}
# devolve o numero da transacao quando termina. O documento 8420 exige data de validade (comportamentos SR e SX):
# validade anterior a hoje faz o ERP recusar o lancamento inteiro, por isso ela e conferida antes do envio.

$MaxRebaixes = 1000

$CamposUnidadeErp = @('baseUrl', 'documento', 'codigoPendencia')
# Uma sessao (token) por endereco de RP Services. Limpa quando usuario/senha mudam em Configuracoes.
$SessoesUnidade = @{}

function Get-UnidadesErp {
    $d = Read-Doc 'unidades_erp'
    $r = @{}
    if ($d -is [System.Collections.IDictionary]) {
        foreach ($k in @($d.Keys)) {
            $u = @{}
            foreach ($n in $CamposUnidadeErp) { $u[$n] = [string]$d[$k][$n] }
            $r[[string]$k] = $u
        }
    }
    return $r
}

# Sem unidade: o padrao. Com unidade: o que foi cadastrado na tela Unidades, e o padrao no que ficou em branco.
function Get-CfgRebaixe([string]$Unidade) {
    $c = @{ documento = '8420'; codigoPendencia = '400'; tipoPendencia = 'OU'; versao = 'v1.4'; baseUrl = [string]$Cfg.erp.baseUrl }
    $pc = $Cfg.PSObject.Properties['prazoCerto']
    if ($pc -and $pc.Value -and $pc.Value.PSObject.Properties['rebaixe']) {
        foreach ($p in $pc.Value.rebaixe.PSObject.Properties) { if ([string]$p.Value) { $c[$p.Name] = [string]$p.Value } }
    }
    if ($Unidade) {
        $u = (Get-UnidadesErp)[$Unidade]
        if ($u) { foreach ($n in $CamposUnidadeErp) { if ($u[$n]) { $c[$n] = $u[$n] } } }
    }
    $c.baseUrl = ([string]$c.baseUrl).TrimEnd('/')
    return $c
}

function Get-SessaoUrl([string]$Url) {
    $Url = $Url.TrimEnd('/')
    if (-not $Url -or $Url -eq ([string]$Cfg.erp.baseUrl).TrimEnd('/')) { return $script:Sessao }
    if (-not $SessoesUnidade.ContainsKey($Url)) {
        $SessoesUnidade[$Url] = New-ErpSessao ([pscustomobject]@{ erp = [pscustomobject]@{ baseUrl = $Url; usuario = [string]$Cfg.erp.usuario; senha = [string]$Cfg.erp.senha } })
    }
    return $SessoesUnidade[$Url]
}

# Sessao do endereco em que o rebaixe foi enviado (o recibo so existe la). Registros antigos: endereco atual da unidade.
function Get-SessaoRebaixe($R) {
    $url = [string]$R['erpUrl']
    if (-not $url) { $url = (Get-CfgRebaixe ([string]$R['unidade'])).baseUrl }
    return Get-SessaoUrl $url
}

function Get-Rebaixes {
    $doc = Read-Doc 'rebaixes'
    if (-not $doc) { $doc = @{ seq = 0; rebaixes = @() } }
    $lista = [System.Collections.ArrayList]::new()
    foreach ($r in @($doc['rebaixes'])) { if ($r) { [void]$lista.Add($r) } }
    return @{ seq = [int]$doc['seq']; rebaixes = $lista }
}

function Save-Rebaixes($Doc) {
    while ($Doc.rebaixes.Count -gt $MaxRebaixes) { $Doc.rebaixes.RemoveAt($Doc.rebaixes.Count - 1) }
    Save-Doc 'rebaixes' @{ seq = [int]$Doc.seq; rebaixes = $Doc.rebaixes.ToArray() }
}

function Get-Agora { (Get-Date).ToString('yyyy-MM-ddTHH:mm:ss') }

# 'yyyy-MM-dd' -> 'dd/MM/yyyy'
function ConvertTo-DataBr([string]$Iso) {
    if ($Iso -match '^(\d{4})-(\d{2})-(\d{2})$') { return "$($Matches[3])/$($Matches[2])/$($Matches[1])" }
    return ''
}

function New-CorpoPendencia($R, $c) {
    $pend = [System.Collections.ArrayList]::new()
    foreach ($i in @($R['itens'])) {
        [void]$pend.Add(@{
            codigoProduto = [long]$i['cod']
            valor = [double]$i['preco']
            quantidadeEmbalagem = 1
            quantidadeUnitaria = [double]$i['q']
            dataValidade = [string](ConvertTo-DataBr ([string]$i['validade']))
            categoriaParticipante = 'SEM_ENTIDADE'
            participante = ''
        })
    }
    $obs = "Rebaixe Prazo Certo n. $($R['id']) - $($R['motivo']) - usuario $($R['usuario'])"
    if ($obs.Length -gt 500) { $obs = $obs.Substring(0, 500) }
    $un = [string]$R['unidade']
    return @{
        Inclusoes = @{
            dataMovimento = (Get-Date).ToString('dd/MM/yyyy')
            unidadeOrigem = $un
            unidadeDestino = $un
            tipoPendencia = $c.tipoPendencia
            codigoPendencia = $c.codigoPendencia
            codigoDocumento = $c.documento
            # Rebaixe nao tem cliente nem fornecedor, mas a v1.4 exige os campos (no cabecalho e em cada item).
            categoriaParticipante = 'SEM_ENTIDADE'
            participante = ''
            observacao = $obs
            pendencias = $pend.ToArray()
        }
    }
}

# Consulta o recibo. Devolve 'enviado', 'processando' ou 'erro' e atualiza o registro.
function Test-ReciboRebaixe($R, [int]$Tentativas) {
    for ($t = 0; $t -lt $Tentativas; $t++) {
        if ($t) { Start-Sleep -Milliseconds 1500 }
        $o = Read-RespostaErp (Invoke-Erp (Get-SessaoRebaixe $R) "/v1.0/pendest/recibo/$($R['recibo'])")
        if ($o.ok -and [string]$o.content) {
            $R['transacao'] = [string]$o.content; $R['status'] = 'enviado'; $R['erro'] = ''; $R['enviadoEm'] = [string](Get-Agora)
            return 'enviado'
        }
        if (-not $o.ok) { $R['status'] = 'erro'; $R['erro'] = "ERP: $($o.mensagem)"; return 'erro' }
    }
    $R['status'] = 'processando'; $R['erro'] = 'O ERP recebeu o rebaixe e ainda está processando. Clique em Reenviar para consultar de novo.'
    return 'processando'
}

# Envia (ou retoma) o rebaixe. Com recibo de uma tentativa anterior, consulta o recibo antes: so inclui de
# novo se o ERP disser que aquele processamento falhou, para nao duplicar a pendencia.
function Send-RebaixeErp($R) {
    $R['tentativas'] = [int]$R['tentativas'] + 1
    $R['ultimaTentativa'] = [string](Get-Agora)
    try {
        if ([string]$R['recibo']) {
            $st = Test-ReciboRebaixe $R 1
            if ($st -ne 'erro') { return }
            $R['recibo'] = ''
        }
        # Configuracao atual da unidade (pode ter sido corrigida desde a ultima tentativa); fica gravada no registro.
        $c = Get-CfgRebaixe ([string]$R['unidade'])
        if (-not $c.baseUrl) { throw 'Endereço do RP Services não configurado para esta unidade.' }
        $R['erpUrl'] = $c.baseUrl; $R['documento'] = $c.documento; $R['codigoPendencia'] = $c.codigoPendencia
        $resp = Invoke-ErpPost (Get-SessaoUrl $c.baseUrl) "/$($c.versao)/pendest/incluir" (New-CorpoPendencia $R $c)
        $o = Read-RespostaErp $resp
        if (-not $o.ok) {
            Write-Host "  Rebaixe $($R['id']): ERP recusou (HTTP $($resp.Status)): $($resp.Body)" -ForegroundColor Yellow
            throw "ERP: $($o.mensagem)"
        }
        if (-not [string]$o.content) { throw 'O ERP aceitou o envio mas não devolveu o recibo.' }
        $R['recibo'] = [string]$o.content
        [void](Test-ReciboRebaixe $R 4)
    } catch {
        $R['status'] = 'erro'
        $R['erro'] = [string]$_.Exception.Message
    }
}

function Test-ItemRebaixe($I, [string]$Hoje) {
    if (-not ([string]$I['cod'] -match '^\d{1,20}$')) { return 'Código de produto inválido.' }
    if (-not ([double]$I['q'] -gt 0)) { return "Quantidade inválida no produto $($I['cod'])." }
    if (-not ([double]$I['preco'] -gt 0)) { return "Novo preço inválido no produto $($I['cod'])." }
    $v = [string]$I['validade']
    if (-not ($v -match '^\d{4}-\d{2}-\d{2}$')) { return "Informe a validade do produto $($I['cod'])." }
    if ($v -lt $Hoje) { return "A validade do produto $($I['cod']) já passou: o ERP só aceita validade a partir de hoje." }
    return ''
}

function ConvertTo-ItemRebaixe($I) {
    return @{
        cod = [string]$I['cod']; desc = [string]$I['desc']; un = [string]$I['un']
        q = [double]$I['q']; preco = [double]$I['preco']; precoAnt = [double]$I['precoAnt']; custo = [double]$I['custo']; validade = [string]$I['validade']
    }
}

# Grava o rebaixe (antes de enviar, para nunca perder o lancamento), envia ao ERP e grava o resultado.
# Itens ja validados por Test-ItemRebaixe. SugestaoId > 0 quando o rebaixe nasceu de uma sugestao do celular.
function New-Rebaixe([string]$Un, $Itens, [string]$Motivo, [string]$Usuario, [int]$SugestaoId) {
    $doc = Get-Rebaixes
    $doc.seq++
    $r = @{
        id = [int]$doc.seq; criadoEm = [string](Get-Agora); unidade = $Un
        motivo = $Motivo; usuario = $Usuario; itens = @($Itens)
        status = 'erro'; erro = ''; recibo = ''; transacao = ''; tentativas = 0; ultimaTentativa = ''; enviadoEm = ''
    }
    if ($SugestaoId -gt 0) { $r['sugestaoId'] = $SugestaoId }
    $doc.rebaixes.Insert(0, $r)
    Save-Rebaixes $doc
    Send-RebaixeErp $r
    Save-Rebaixes $doc
    return $r
}

function Invoke-RotaUnidadesErp($Ctx, [string]$Caminho, [string]$Metodo) {
    if ($Caminho -eq '/api/pc/unidades-erp' -and $Metodo -eq 'GET') {
        $p = Get-CfgRebaixe
        return Send-Json $Ctx 200 @{
            padrao = @{ baseUrl = [string]$p.baseUrl; documento = [string]$p.documento; codigoPendencia = [string]$p.codigoPendencia }
            unidades = (Get-UnidadesErp)
        }
    }

    if ($Caminho -eq '/api/pc/unidades-erp' -and $Metodo -eq 'POST') {
        $corpo = Read-CorpoJson $Ctx
        $un = [string]$corpo['unidade']
        if (-not ($un -match '^\d{1,6}$')) { return Send-Json $Ctx 400 @{ erro = 'Unidade inválida.' } }
        $url = ([string]$corpo['baseUrl']).Trim().TrimEnd('/')
        $docto = ([string]$corpo['documento']).Trim()
        $cod = ([string]$corpo['codigoPendencia']).Trim()
        if ($url -and -not (Test-UrlApi $url)) { return Send-Json $Ctx 400 @{ erro = 'Endereço do RP Services inválido. Ex.: http://servidor:59000' } }
        if ($docto -and -not ($docto -match '^\d{1,10}$')) { return Send-Json $Ctx 400 @{ erro = 'O documento deve ter só números.' } }
        if ($cod -and -not ($cod -match '^\d{1,10}$')) { return Send-Json $Ctx 400 @{ erro = 'O código da pendência deve ter só números.' } }
        $mapa = Get-UnidadesErp
        if ($url -or $docto -or $cod) { $mapa[$un] = @{ baseUrl = $url; documento = $docto; codigoPendencia = $cod } }
        else { $mapa.Remove($un) }
        Save-Doc 'unidades_erp' $mapa
        return Send-Json $Ctx 200 @{ ok = $true; unidades = $mapa }
    }

    if ($Caminho -eq '/api/pc/unidades-erp/testar' -and $Metodo -eq 'POST') {
        $corpo = Read-CorpoJson $Ctx
        $url = ([string]$corpo['baseUrl']).Trim().TrimEnd('/')
        if (-not $url) { $url = ([string]$Cfg.erp.baseUrl).TrimEnd('/') }
        if (-not (Test-UrlApi $url)) { return Send-Json $Ctx 200 @{ ok = $false; mensagem = 'Endereço do RP Services inválido.' } }
        $cfgTeste = [pscustomobject]@{ erp = [pscustomobject]@{ baseUrl = $url; usuario = [string]$Cfg.erp.usuario; senha = [string]$Cfg.erp.senha } }
        try {
            Connect-Erp (New-ErpSessao $cfgTeste)
            return Send-Json $Ctx 200 @{ ok = $true; mensagem = "Conexão estabelecida com $url." }
        } catch {
            return Send-Json $Ctx 200 @{ ok = $false; mensagem = [string]$_.Exception.Message }
        }
    }

    return Send-Json $Ctx 404 @{ erro = 'Rota nao encontrada' }
}

function Invoke-RotaRebaixe($Ctx, [string]$Caminho, [string]$Metodo) {
    if ($Caminho -eq '/api/pc/rebaixes' -and $Metodo -eq 'GET') {
        $doc = Get-Rebaixes
        return Send-Json $Ctx 200 @{ rebaixes = $doc.rebaixes.ToArray() }
    }

    if ($Caminho -eq '/api/pc/rebaixes' -and $Metodo -eq 'POST') {
        $corpo = Read-CorpoJson $Ctx
        $un = [string]$corpo['unidade']
        if (-not ($un -match '^\d{1,6}$')) { return Send-Json $Ctx 400 @{ erro = 'Unidade inválida.' } }
        $itens = @($corpo['itens'] | Where-Object { $_ })
        if (-not $itens.Count) { return Send-Json $Ctx 400 @{ erro = 'Informe ao menos um produto.' } }
        $hoje = (Get-Date).ToString('yyyy-MM-dd')
        $limpos = [System.Collections.ArrayList]::new()
        foreach ($i in $itens) {
            $e = Test-ItemRebaixe $i $hoje
            if ($e) { return Send-Json $Ctx 400 @{ erro = $e } }
            [void]$limpos.Add((ConvertTo-ItemRebaixe $i))
        }
        $r = New-Rebaixe $un $limpos.ToArray() ([string]$corpo['motivo']) ([string]$corpo['usuario']) 0
        return Send-Json $Ctx 200 @{ rebaixe = $r }
    }

    if ($Caminho -eq '/api/pc/rebaixes/reenviar' -and $Metodo -eq 'POST') {
        $corpo = Read-CorpoJson $Ctx
        $doc = Get-Rebaixes
        # Laco em vez de Where-Object: o pipeline embrulha o registro em PSObject e quebra o JavaScriptSerializer.
        $r = $null
        foreach ($x in $doc.rebaixes) { if ([int]$x['id'] -eq [int]$corpo['id']) { $r = $x; break } }
        if (-not $r) { return Send-Json $Ctx 404 @{ erro = 'Rebaixe não encontrado.' } }
        if ([string]$r['status'] -ne 'enviado') {
            Send-RebaixeErp $r
            Save-Rebaixes $doc
        }
        return Send-Json $Ctx 200 @{ rebaixe = $r }
    }

    # O que o ERP gravou para o rebaixe: GET /v1.2/pendest/pendenciaestoque/lastid/0?Transacao=...
    if ($Caminho -match '^/api/pc/rebaixes/(\d+)/erp$' -and $Metodo -eq 'GET') {
        $id = [int]$Matches[1]
        $doc = Get-Rebaixes
        $r = $null
        foreach ($x in $doc.rebaixes) { if ([int]$x['id'] -eq $id) { $r = $x; break } }
        if (-not $r) { return Send-Json $Ctx 404 @{ erro = 'Rebaixe não encontrado.' } }
        $tr = [string]$r['transacao']
        if (-not $tr) { return Send-Json $Ctx 200 @{ pendencias = @(); mensagem = 'Este rebaixe ainda não tem transação no RP Info.' } }
        $resp = Invoke-Erp (Get-SessaoRebaixe $r) "/v1.2/pendest/pendenciaestoque/lastid/0?Transacao=$([uri]::EscapeDataString($tr))"
        $o = Read-RespostaErp $resp
        if (-not $o.ok) { return Send-Json $Ctx 502 @{ erro = "RP Info: $($o.mensagem)" } }
        $bruto = $Json.DeserializeObject($resp.Body)
        $lista = [System.Collections.ArrayList]::new()
        foreach ($p in @($bruto['response']['pendencias'])) {
            if (-not $p) { continue }
            [void]$lista.Add(@{
                operacao = [string]$p['operacao']; sequencial = [int]$p['sequencial']; status = [string]$p['status']
                dataMvto = [string]$p['dataMvto']; codigoProduto = [string]$p['codigoProduto']
                qtde = [double]$p['qtde']; qEmb = [double]$p['qEmb']; valor = [double]$p['valor']
                ctCompra = [double]$p['ctCompra']; ctMedio = [double]$p['ctMedio']; dataValidade = [string]$p['dataValidade']
                qtdeBaixada = [double]$p['qtdeBaixada']; transacaoBaixa = [string]$p['transacaoBaixa']; dataBaixa = [string]$p['dataBaixa']
            })
        }
        return Send-Json $Ctx 200 @{ pendencias = $lista.ToArray() }
    }

    return Send-Json $Ctx 404 @{ erro = 'Rota nao encontrada' }
}
