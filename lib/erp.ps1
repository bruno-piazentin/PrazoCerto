# Cliente da API RP Info (ERP). Carregado pelo servidor e por cada runspace de sincronizacao.

Add-Type -AssemblyName System.Web.Extensions

$Json = New-Object System.Web.Script.Serialization.JavaScriptSerializer
$Json.MaxJsonLength = [int]::MaxValue

# Campos mantidos no cache local da grade. O detalhe completo e consultado ao vivo no ERP.
$CamposGrade = @(
    'Codigo', 'CodigoBarras', 'Descricao', 'Complemento', 'Marca',
    'CodigoDepartamento', 'Departamento', 'Grupo', 'Balanca', 'TipoEmbalagem', 'QuantidadeEmbalagem',
    'Preco', 'PrecoNormal', 'Oferta', 'DataOferta',
    'Estoque', 'EstoqueMinimo', 'EstoqueMaximo',
    'CustoMedio', 'CustoCompra', 'Margem',
    'Ativo', 'Status', 'Bloqueado', 'CodigoNCM', 'DataHoraManutencao'
)

function New-ErpSessao($Cfg) {
    @{ Cfg = $Cfg; Token = $null; Expira = [datetime]::MinValue }
}

# Executa a chamada HTTP e devolve @{ Status; Body } sem lancar excecao para respostas 4xx/5xx.
function Invoke-ErpHttp($Sessao, [string]$Metodo, [string]$Caminho, [string]$Corpo) {
    $url = $Sessao.Cfg.erp.baseUrl.TrimEnd('/') + $Caminho
    $wc = New-Object System.Net.WebClient
    $wc.Encoding = [Text.Encoding]::UTF8
    $wc.Headers['Content-Type'] = 'application/json'
    if ($Sessao.Token) { $wc.Headers['token'] = $Sessao.Token }
    try {
        if ($Metodo -eq 'POST') { $body = $wc.UploadString($url, 'POST', $Corpo) }
        else { $body = $wc.DownloadString($url) }
        return @{ Status = 200; Body = $body }
    } catch [System.Net.WebException] {
        $resp = $_.Exception.Response
        if (-not $resp) { throw "Falha de comunicacao com o ERP ($url): $($_.Exception.Message)" }
        $reader = New-Object System.IO.StreamReader($resp.GetResponseStream(), [Text.Encoding]::UTF8)
        $body = $reader.ReadToEnd()
        $reader.Close()
        return @{ Status = [int]$resp.StatusCode; Body = $body }
    } finally {
        $wc.Dispose()
    }
}

function Get-ErpMensagem($Obj, $Resp) {
    try {
        if ($Obj.response.message) { return [string]$Obj.response.message }
        if ($Obj.response.messages) { return [string]$Obj.response.messages[0].message }
        if ($Obj.error) { return [string]$Obj.error }
    } catch { }
    return "HTTP $($Resp.Status)"
}

function Connect-Erp($Sessao) {
    $Sessao.Token = $null
    $corpo = $Json.Serialize(@{ usuario = [string]$Sessao.Cfg.erp.usuario; senha = [string]$Sessao.Cfg.erp.senha })
    $r = Invoke-ErpHttp $Sessao 'POST' '/v1.2/auth' $corpo
    $obj = $null
    try { $obj = $Json.DeserializeObject($r.Body) } catch { }
    if ($r.Status -ne 200 -or -not $obj -or $obj.response.status -ne 'ok') {
        throw "Falha na autenticacao no ERP: $(Get-ErpMensagem $obj $r)"
    }
    # Ate a 5.0.3 o token vinha em response.content; a partir da 5.0.8 vem direto em response.
    $dadosAuth = $obj.response
    if ($obj.response.content -and $obj.response.content.token) { $dadosAuth = $obj.response.content }
    if (-not [string]$dadosAuth.token) { throw 'Falha na autenticacao no ERP: a resposta do login nao trouxe o token.' }
    $Sessao.Token = [string]$dadosAuth.token
    # Renova 1 minuto antes do vencimento informado pelo ERP (padrao 1 hora se nao vier).
    $seg = [int]$dadosAuth.expiresIn; if ($seg -le 60) { $seg = 3600 }
    $Sessao.Expira = (Get-Date).AddSeconds($seg - 60)
}

# GET autenticado. Renova o token quando vencido ou recusado (o ERP responde 403 para token invalido).
function Invoke-Erp($Sessao, [string]$Caminho) {
    if (-not $Sessao.Token -or (Get-Date) -ge $Sessao.Expira) { Connect-Erp $Sessao }
    $r = Invoke-ErpHttp $Sessao 'GET' $Caminho
    if ($r.Status -eq 401 -or $r.Status -eq 403) {
        Connect-Erp $Sessao
        $r = Invoke-ErpHttp $Sessao 'GET' $Caminho
    }
    return $r
}

# POST autenticado ($Corpo e serializado aqui). Mesma renovacao de token do GET.
function Invoke-ErpPost($Sessao, [string]$Caminho, $Corpo) {
    if (-not $Sessao.Token -or (Get-Date) -ge $Sessao.Expira) { Connect-Erp $Sessao }
    $txt = $Json.Serialize($Corpo)
    $r = Invoke-ErpHttp $Sessao 'POST' $Caminho $txt
    if ($r.Status -eq 401 -or $r.Status -eq 403) {
        Connect-Erp $Sessao
        $r = Invoke-ErpHttp $Sessao 'POST' $Caminho $txt
    }
    return $r
}

# Le a resposta do ERP aceitando os dois formatos: { response: { status, messages, content } } e
# { status, messages, content } (o /v1.6/pendest/incluir documenta o segundo).
function Read-RespostaErp($Resp) {
    $obj = $null
    try { $obj = $Json.DeserializeObject($Resp.Body) } catch { }
    $o = $obj
    if ($obj -is [System.Collections.IDictionary] -and $obj.ContainsKey('response')) { $o = $obj['response'] }
    $ok = $Resp.Status -eq 200 -and $o -is [System.Collections.IDictionary] -and [string]$o['status'] -eq 'ok'
    $msgs = @()
    if ($o -is [System.Collections.IDictionary]) {
        foreach ($m in @($o['messages'])) { if ($m -is [System.Collections.IDictionary] -and $m['message']) { $msgs += [string]$m['message'] } }
        if (-not $msgs.Count -and $o['message']) { $msgs += [string]$o['message'] }
    }
    if (-not $msgs.Count) {
        $bruto = ([string]$Resp.Body).Trim()
        if ($bruto.Length -gt 400) { $bruto = $bruto.Substring(0, 400) + '...' }
        $msgs += "HTTP $($Resp.Status)$(if ($bruto) { ": $bruto" })"
    }
    $conteudo = $null
    if ($o -is [System.Collections.IDictionary]) { $conteudo = $o['content'] }
    return @{ ok = $ok; mensagem = ($msgs -join ' | '); content = $conteudo }
}

# GET autenticado que exige response.status = ok; devolve o objeto desserializado.
function Get-ErpDados($Sessao, [string]$Caminho) {
    $r = Invoke-Erp $Sessao $Caminho
    $obj = $null
    try { $obj = $Json.DeserializeObject($r.Body) } catch { }
    if ($r.Status -ne 200 -or -not $obj -or $obj.response.status -ne 'ok') {
        throw (Get-ErpMensagem $obj $r)
    }
    return $obj
}

function ConvertTo-ProdutoGrade($Produto) {
    $o = New-Object 'System.Collections.Generic.Dictionary[string,object]'
    foreach ($c in $CamposGrade) {
        if ($Produto.ContainsKey($c)) { $o[$c] = $Produto[$c] }
    }
    # A listagem nao traz "Estoque"; usa o estoque 1 (loja) como equivalente.
    if (-not $o.ContainsKey('Estoque') -and $Produto.ContainsKey('Estoque1')) { $o['Estoque'] = $Produto['Estoque1'] }
    return $o
}
