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
    $Sessao.Token = $obj.response.content.token
    # Renova 1 minuto antes do vencimento informado pelo ERP.
    $Sessao.Expira = (Get-Date).AddSeconds([int]$obj.response.content.expiresIn - 60)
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
