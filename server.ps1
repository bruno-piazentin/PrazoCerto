# Servidor local do Cadastro de Produtos.
# Serve a tela (pasta public) e expoe uma API que faz a ponte com o ERP RP Info,
# mantendo usuario/senha/token apenas no servidor.
#
#   GET  /api/unidades                 unidades (lojas) cadastradas no ERP
#   GET  /api/produtos?cnpj=           cache local da ultima sincronizacao
#   POST /api/sincronizar?cnpj=        inicia a sincronizacao em segundo plano
#   GET  /api/sincronizar/status       andamento da sincronizacao
#   GET  /api/produto/{codigo}?cnpj=   consulta ao vivo de /v3.2/produtounidade/{codigo}/unidade/{CNPJ}/detalhado/estoque
#
# Prazo Certo (tela em /prazo-certo/). POSTs exigem o cabecalho X-Prazo-Certo: 1, o que impede que
# outro site aberto no navegador dispare essas rotas (o header forca preflight de CORS, que nao e atendido).
#   GET  /api/pc/config                url/usuario da API e preferencias (a senha nunca e devolvida)
#   POST /api/pc/config                salva url/usuario/senha em config.json e as preferencias
#   POST /api/pc/testar                testa autenticacao com url/usuario/senha informados
#   POST /api/pc/sincronizar           inicia a sincronizacao dos tipos informados ({ tipos: [...] })
#   GET  /api/pc/sincronizar/status    andamento da sincronizacao
#   GET  /api/pc/dados/{nome}          tabela importada (unidades, fornecedores, produtos_{CNPJ}, ...)
#   /api/pc/val...                     assistente Val (IA), ver lib/val.ps1
#   /api/pc/rebaixes...                rebaixes e envio ao ERP como pendencia de estoque, ver lib/rebaixe.ps1
#   /api/pc/unidades-erp...            RP Services, documento e codigo da pendencia de cada unidade, ver lib/rebaixe.ps1
#   /api/pc/movimentos                 baixas, rebaixes e perdas automaticas (tela Movimento e Relatorios), ver lib/movimentos.ps1
#   /api/pc/sugestoes...               sugestoes de rebaixe lancadas no celular, ver lib/sugestoes.ps1
param([switch]$NaoAbrirNavegador, [string]$Abrir = '')

$ErrorActionPreference = 'Stop'
$Raiz = $PSScriptRoot
$Publico = Join-Path $Raiz 'public'
$Cfg = Get-Content (Join-Path $Raiz 'config.json') -Raw -Encoding UTF8 | ConvertFrom-Json
. (Join-Path $Raiz 'lib\erp.ps1')

$Sessao = New-ErpSessao $Cfg
$CacheUnidades = $null
$Estado = [hashtable]::Synchronized(@{
    executando = $false; fase = ''; cnpj = ''; encontrados = 0; total = 0
    progresso = $null; errosPorTrabalhador = $null
    sucesso = $null; mensagem = ''; inicio = $null; fim = $null
})
$TarefaSinc = $null
$EstadoPc = [hashtable]::Synchronized(@{
    executando = $false; etapa = ''; detalhe = ''; sucesso = $null; mensagem = ''; inicio = $null; fim = $null
})
$TarefaPc = $null
$TiposPc = @('unidades', 'marcas', 'fornecedores', 'produtos', 'validades', 'grupos', 'departamentos', 'cidades')
$Utf8SemBom = New-Object System.Text.UTF8Encoding $false
. (Join-Path $Raiz 'lib\mobile.ps1')
. (Join-Path $Raiz 'lib\val.ps1')
. (Join-Path $Raiz 'lib\rebaixe.ps1')
. (Join-Path $Raiz 'lib\movimentos.ps1')
. (Join-Path $Raiz 'lib\sugestoes.ps1')

$TiposConteudo = @{
    '.html' = 'text/html; charset=utf-8'; '.js' = 'application/javascript; charset=utf-8'
    '.css' = 'text/css; charset=utf-8'; '.json' = 'application/json; charset=utf-8'
    '.svg' = 'image/svg+xml'; '.ico' = 'image/x-icon'; '.png' = 'image/png'
}

function Send-Bytes($Ctx, [int]$Status, [string]$Tipo, [byte[]]$Bytes) {
    $resp = $Ctx.Response
    $resp.StatusCode = $Status
    $resp.ContentType = $Tipo
    $resp.Headers['Cache-Control'] = 'no-store'
    $aceitaGzip = "$($Ctx.Request.Headers['Accept-Encoding'])" -match 'gzip'
    if ($aceitaGzip -and $Bytes.Length -gt 2048) {
        $ms = New-Object System.IO.MemoryStream
        $gz = New-Object System.IO.Compression.GZipStream($ms, [System.IO.Compression.CompressionMode]::Compress)
        $gz.Write($Bytes, 0, $Bytes.Length)
        $gz.Close()
        $Bytes = $ms.ToArray()
        $resp.Headers['Content-Encoding'] = 'gzip'
    }
    $resp.ContentLength64 = $Bytes.Length
    $resp.OutputStream.Write($Bytes, 0, $Bytes.Length)
}

function Send-Json($Ctx, [int]$Status, $Obj) {
    Send-Bytes $Ctx $Status 'application/json; charset=utf-8' ([Text.Encoding]::UTF8.GetBytes($Json.Serialize($Obj)))
}

function Test-Cnpj([string]$Cnpj) { $Cnpj -match '^\d{14}$' }

function Get-StatusSinc {
    $proc = 0; $err = 0
    if ($Estado.progresso) { $proc = ($Estado.progresso | Measure-Object -Sum).Sum }
    if ($Estado.errosPorTrabalhador) { $err = ($Estado.errosPorTrabalhador | Measure-Object -Sum).Sum }
    @{
        executando = $Estado.executando; fase = $Estado.fase; cnpj = $Estado.cnpj
        encontrados = $Estado.encontrados; total = $Estado.total; processados = $proc; falhas = $err
        sucesso = $Estado.sucesso; mensagem = $Estado.mensagem; inicio = $Estado.inicio; fim = $Estado.fim
    }
}

function Start-Sincronizacao([string]$Cnpj) {
    if ($script:TarefaSinc) { $script:TarefaSinc.PS.Dispose(); $script:TarefaSinc.Runspace.Dispose() }
    $Estado.executando = $true
    $Estado.fase = 'Iniciando'; $Estado.cnpj = $Cnpj
    $Estado.encontrados = 0; $Estado.total = 0
    $Estado.progresso = $null; $Estado.errosPorTrabalhador = $null
    $Estado.sucesso = $null; $Estado.mensagem = ''
    $Estado.inicio = (Get-Date).ToString('yyyy-MM-ddTHH:mm:ss'); $Estado.fim = $null

    $rs = [runspacefactory]::CreateRunspace()
    $rs.Open()
    $ps = [powershell]::Create()
    $ps.Runspace = $rs
    $script_ = Get-Content (Join-Path $Raiz 'lib\sincronizacao.ps1') -Raw -Encoding UTF8
    [void]$ps.AddScript($script_).AddArgument($Estado).AddArgument($Cfg).AddArgument($Raiz).AddArgument($Cnpj)
    $script:TarefaSinc = @{ PS = $ps; Runspace = $rs; Handle = $ps.BeginInvoke() }
}

function Read-CorpoJson($Ctx) {
    $reader = New-Object System.IO.StreamReader($Ctx.Request.InputStream, [Text.Encoding]::UTF8)
    $txt = $reader.ReadToEnd()
    $reader.Close()
    if (-not $txt) { return @{} }
    return $Json.DeserializeObject($txt)
}

function Test-UrlApi([string]$Url) { $Url -match '^https?://[^\s/]+(:\d+)?(/\S*)?$' }

function Start-SincronizacaoPc([string[]]$Tipos) {
    if ($script:TarefaPc) { $script:TarefaPc.PS.Dispose(); $script:TarefaPc.Runspace.Dispose() }
    $EstadoPc.executando = $true
    $EstadoPc.etapa = 'Iniciando'; $EstadoPc.detalhe = ''
    $EstadoPc.sucesso = $null; $EstadoPc.mensagem = ''
    $EstadoPc.inicio = (Get-Date).ToString('yyyy-MM-ddTHH:mm:ss'); $EstadoPc.fim = $null

    $rs = [runspacefactory]::CreateRunspace()
    $rs.Open()
    $ps = [powershell]::Create()
    $ps.Runspace = $rs
    $script_ = Get-Content (Join-Path $Raiz 'lib\prazocerto.ps1') -Raw -Encoding UTF8
    [void]$ps.AddScript($script_).AddArgument($EstadoPc).AddArgument($Cfg).AddArgument($Raiz).AddArgument([string[]]$Tipos)
    $script:TarefaPc = @{ PS = $ps; Runspace = $rs; Handle = $ps.BeginInvoke() }
}

function Get-StatusPc {
    @{
        executando = [bool]$EstadoPc.executando; etapa = [string]$EstadoPc.etapa; detalhe = [string]$EstadoPc.detalhe
        sucesso = $EstadoPc.sucesso; mensagem = [string]$EstadoPc.mensagem; inicio = $EstadoPc.inicio; fim = $EstadoPc.fim
    }
}

function Invoke-RotaPc($Ctx, [string]$Caminho, [string]$Metodo) {
    if ($Metodo -eq 'POST' -and $Ctx.Request.Headers['X-Prazo-Certo'] -ne '1') {
        return Send-Json $Ctx 403 @{ erro = 'Requisicao recusada' }
    }
    if ($Caminho.StartsWith('/api/pc/m/')) { return Invoke-RotaMobile $Ctx $Caminho $Metodo }
    if ($RotasCompartilhadas -contains $Caminho) { return Invoke-RotaCompartilhada $Ctx $Caminho $Metodo }
    if ($Caminho.StartsWith('/api/pc/val')) { return Invoke-RotaVal $Ctx $Caminho $Metodo }
    if ($Caminho.StartsWith('/api/pc/rebaixes')) { return Invoke-RotaRebaixe $Ctx $Caminho $Metodo }
    if ($Caminho.StartsWith('/api/pc/unidades-erp')) { return Invoke-RotaUnidadesErp $Ctx $Caminho $Metodo }
    if ($Caminho -eq '/api/pc/movimentos') { return Invoke-RotaMovimentos $Ctx $Caminho $Metodo }
    if ($Caminho.StartsWith('/api/pc/sugestoes')) { return Invoke-RotaSugestoes $Ctx $Caminho $Metodo }

    if ($Caminho -eq '/api/pc/config' -and $Metodo -eq 'GET') {
        $pref = $null
        $arq = Join-Path $Raiz 'dados\pc_config.json'
        if (Test-Path $arq) { $pref = $Json.DeserializeObject([System.IO.File]::ReadAllText($arq, $Utf8SemBom)) }
        return Send-Json $Ctx 200 @{
            url = [string]$Cfg.erp.baseUrl; usuario = [string]$Cfg.erp.usuario
            temSenha = [bool]([string]$Cfg.erp.senha); preferencias = $pref
        }
    }

    if ($Caminho -eq '/api/pc/config' -and $Metodo -eq 'POST') {
        $corpo = Read-CorpoJson $Ctx
        $url = ([string]$corpo['url']).Trim().TrimEnd('/')
        $usuario = ([string]$corpo['usuario']).Trim()
        if (-not (Test-UrlApi $url)) { return Send-Json $Ctx 400 @{ erro = 'Endereco da API invalido' } }
        if (-not $usuario) { return Send-Json $Ctx 400 @{ erro = 'Informe o usuario da API' } }
        # Parte do arquivo atual em disco (pode ter sido editado à mão) para não perder outras chaves.
        $arqCfg = Join-Path $Raiz 'config.json'
        $script:Cfg = Get-Content $arqCfg -Raw -Encoding UTF8 | ConvertFrom-Json
        $Cfg = $script:Cfg
        $Cfg.erp.baseUrl = $url
        $Cfg.erp.usuario = $usuario
        if ([string]$corpo['senha']) { $Cfg.erp.senha = [string]$corpo['senha'] }
        [System.IO.File]::WriteAllText($arqCfg, ($Cfg | ConvertTo-Json -Depth 6), $Utf8SemBom)
        # Credenciais podem ter mudado: descarta token e cache das chamadas ao vivo.
        $script:Sessao = New-ErpSessao $Cfg
        $script:CacheUnidades = $null
        $SessoesUnidade.Clear()
        if ($corpo['preferencias']) {
            $dir = Join-Path $Raiz 'dados'
            if (-not (Test-Path $dir)) { New-Item -ItemType Directory $dir | Out-Null }
            [System.IO.File]::WriteAllText((Join-Path $dir 'pc_config.json'), $Json.Serialize($corpo['preferencias']), $Utf8SemBom)
        }
        return Send-Json $Ctx 200 @{ ok = $true; temSenha = [bool]([string]$Cfg.erp.senha) }
    }

    if ($Caminho -eq '/api/pc/testar' -and $Metodo -eq 'POST') {
        $corpo = Read-CorpoJson $Ctx
        $url = ([string]$corpo['url']).Trim().TrimEnd('/')
        if (-not (Test-UrlApi $url)) { return Send-Json $Ctx 200 @{ ok = $false; mensagem = 'Endereco da API invalido.' } }
        $senha = [string]$corpo['senha']
        if (-not $senha) { $senha = [string]$Cfg.erp.senha }
        $cfgTeste = [pscustomobject]@{ erp = [pscustomobject]@{ baseUrl = $url; usuario = ([string]$corpo['usuario']).Trim(); senha = $senha } }
        try {
            Connect-Erp (New-ErpSessao $cfgTeste)
            return Send-Json $Ctx 200 @{ ok = $true; mensagem = 'Conexao estabelecida. Autenticacao aceita pela API.' }
        } catch {
            return Send-Json $Ctx 200 @{ ok = $false; mensagem = [string]$_.Exception.Message }
        }
    }

    if ($Caminho -eq '/api/pc/sincronizar' -and $Metodo -eq 'POST') {
        $corpo = Read-CorpoJson $Ctx
        $tipos = @(@($corpo['tipos']) | ForEach-Object { [string]$_ } | Where-Object { $TiposPc -contains $_ })
        if (-not $tipos.Count) { return Send-Json $Ctx 400 @{ erro = 'Nenhum tipo de comunicacao valido' } }
        if ($EstadoPc.executando) { return Send-Json $Ctx 409 (Get-StatusPc) }
        Start-SincronizacaoPc $tipos
        return Send-Json $Ctx 202 (Get-StatusPc)
    }

    if ($Caminho -eq '/api/pc/sincronizar/status' -and $Metodo -eq 'GET') {
        return Send-Json $Ctx 200 (Get-StatusPc)
    }

    if ($Caminho -match '^/api/pc/dados/(unidades|fornecedores|grupos|departamentos|cidades|marcas|historico|produtos_\d{14}|validades_\d{14})$' -and $Metodo -eq 'GET') {
        $arq = Join-Path $Raiz "dados\pc_$($Matches[1]).json"
        if (-not (Test-Path $arq)) { return Send-Json $Ctx 404 @{ erro = 'Ainda nao sincronizado' } }
        return Send-Bytes $Ctx 200 'application/json; charset=utf-8' ([System.IO.File]::ReadAllBytes($arq))
    }

    return Send-Json $Ctx 404 @{ erro = 'Rota nao encontrada' }
}

function Invoke-Rota($Ctx) {
    $req = $Ctx.Request
    $caminho = $req.Url.AbsolutePath
    $metodo = $req.HttpMethod
    $cnpj = "$($req.QueryString['cnpj'])"

    # Rotas do celular aceitam chamadas de outra origem: o app pode estar configurado para outro servidor.
    # A autenticacao e pelo cabecalho X-Token (sem cookie), entao liberar a origem nao abre CSRF.
    $rotaCelular = $caminho -eq '/api/pc/login' -or $caminho.StartsWith('/api/pc/m/')
    if ($rotaCelular) {
        $Ctx.Response.Headers['Access-Control-Allow-Origin'] = '*'
        $Ctx.Response.Headers['Access-Control-Allow-Headers'] = 'Content-Type, X-Prazo-Certo, X-Token'
        $Ctx.Response.Headers['Access-Control-Allow-Methods'] = 'GET, POST'
        if ($metodo -eq 'OPTIONS') { $Ctx.Response.StatusCode = 204; return }
    }

    # Pela rede (celular) so o app mobile e as rotas dele; a versao web e a configuracao do ERP ficam no PC.
    if (-not $req.IsLocal) {
        $liberado = $caminho -eq '/api/pc/login' -or $caminho.StartsWith('/api/pc/m/') -or $caminho -eq '/prazo-certo/mobile' -or $caminho.StartsWith('/prazo-certo/mobile/')
        if (-not $liberado) { return Send-Bytes $Ctx 403 'text/plain; charset=utf-8' ([Text.Encoding]::UTF8.GetBytes('Acesso permitido somente pelo computador do servidor')) }
    }

    if ($caminho.StartsWith('/api/pc/')) { return Invoke-RotaPc $Ctx $caminho $metodo }

    if ($caminho -eq '/api/unidades' -and $metodo -eq 'GET') {
        if (-not $script:CacheUnidades) {
            $obj = Get-ErpDados $Sessao '/v1.6/unidades'
            $script:CacheUnidades = @($obj.response.content | ForEach-Object {
                @{ codigo = $_.codigo; nome = $_.nome; nomeReduzido = $_.nomeReduzido; cnpj = $_.cnpj; municipio = $_.municipio; uf = $_.uf }
            })
        }
        return Send-Json $Ctx 200 @{ unidades = $script:CacheUnidades }
    }

    if ($caminho -eq '/api/produtos' -and $metodo -eq 'GET') {
        if (-not (Test-Cnpj $cnpj)) { return Send-Json $Ctx 400 @{ erro = 'CNPJ invalido' } }
        $arq = Join-Path $Raiz "dados\produtos_$cnpj.json"
        if (-not (Test-Path $arq)) { return Send-Json $Ctx 200 @{ cnpj = $cnpj; sincronizadoEm = $null; total = 0; produtos = @() } }
        return Send-Bytes $Ctx 200 'application/json; charset=utf-8' ([System.IO.File]::ReadAllBytes($arq))
    }

    if ($caminho -eq '/api/sincronizar' -and $metodo -eq 'POST') {
        if (-not (Test-Cnpj $cnpj)) { return Send-Json $Ctx 400 @{ erro = 'CNPJ invalido' } }
        if ($Estado.executando) { return Send-Json $Ctx 409 @{ erro = 'Ja existe uma sincronizacao em andamento'; status = (Get-StatusSinc) } }
        Start-Sincronizacao $cnpj
        return Send-Json $Ctx 202 (Get-StatusSinc)
    }

    if ($caminho -eq '/api/sincronizar/status' -and $metodo -eq 'GET') {
        return Send-Json $Ctx 200 (Get-StatusSinc)
    }

    if ($caminho -match '^/api/produto/(\d{1,20})$' -and $metodo -eq 'GET') {
        $codigo = $Matches[1]
        if (-not (Test-Cnpj $cnpj)) { return Send-Json $Ctx 400 @{ erro = 'CNPJ invalido' } }
        try {
            $obj = Get-ErpDados $Sessao "/v3.2/produtounidade/$codigo/unidade/$cnpj/detalhado/estoque?loadCodBarrasAlt=true"
        } catch {
            return Send-Json $Ctx 404 @{ erro = $_.Exception.Message }
        }
        $p = @($obj.response.produtos)
        if ($p.Count -eq 0) { return Send-Json $Ctx 404 @{ erro = "Produto $codigo nao encontrado" } }
        return Send-Json $Ctx 200 @{ produto = $p[0] }
    }

    if ($caminho.StartsWith('/api/')) { return Send-Json $Ctx 404 @{ erro = 'Rota nao encontrada' } }

    # Arquivos estaticos (restritos a pasta public).
    if ($metodo -ne 'GET') { return Send-Json $Ctx 405 @{ erro = 'Metodo nao permitido' } }
    $rel = [Uri]::UnescapeDataString($caminho.TrimStart('/'))
    if (-not $rel -or $rel.EndsWith('/')) { $rel += 'index.html' }
    $arq = [System.IO.Path]::GetFullPath((Join-Path $Publico $rel))
    if ($arq.StartsWith($Publico + [IO.Path]::DirectorySeparatorChar) -and (Test-Path $arq -PathType Container)) {
        $Ctx.Response.Redirect("/$($rel.TrimEnd('/'))/")
        return
    }
    if (-not $arq.StartsWith($Publico + [IO.Path]::DirectorySeparatorChar) -or -not (Test-Path $arq -PathType Leaf)) {
        return Send-Bytes $Ctx 404 'text/plain; charset=utf-8' ([Text.Encoding]::UTF8.GetBytes('Nao encontrado'))
    }
    $tipo = $TiposConteudo[[IO.Path]::GetExtension($arq).ToLower()]
    if (-not $tipo) { $tipo = 'application/octet-stream' }
    Send-Bytes $Ctx 200 $tipo ([System.IO.File]::ReadAllBytes($arq))
}

$porta = $Cfg.servidor.porta
$prefixo = "http://localhost:$porta/"
# servidor.rede = true: escuta tambem na rede local, para o celular. Exige liberar a porta uma vez
# (prompt de administrador): netsh http add urlacl url=http://+:PORTA/ user=Todos  e a regra do firewall.
$naRede = $false
$listener = New-Object System.Net.HttpListener
if ($Cfg.servidor.rede) {
    $listener.Prefixes.Add("http://+:$porta/")
    try { $listener.Start(); $naRede = $true }
    catch {
        Write-Host "  Nao foi possivel escutar na rede (porta $porta nao liberada). Rodando so neste computador." -ForegroundColor Yellow
        Write-Host "  Para liberar, num prompt de administrador:" -ForegroundColor Yellow
        Write-Host "    netsh http add urlacl url=http://+:$porta/ sddl=D:(A;;GX;;;WD)"
        Write-Host "    netsh advfirewall firewall add rule name=`"Prazo Certo $porta`" dir=in action=allow protocol=TCP localport=$porta profile=private"
        $listener.Close(); $listener = New-Object System.Net.HttpListener
    }
}
if (-not $naRede) { $listener.Prefixes.Add($prefixo); $listener.Start() }
Write-Host ''
Write-Host "  Cadastro de Produtos rodando em $prefixo" -ForegroundColor Green
Write-Host "  ERP: $($Cfg.erp.baseUrl)"
Write-Host '  Pressione Ctrl+C para encerrar.'
Write-Host ''
Write-Host "  Prazo Certo:          ${prefixo}prazo-certo/"
if ($naRede) {
    $ips = [System.Net.Dns]::GetHostAddresses([System.Net.Dns]::GetHostName()) | Where-Object { $_.AddressFamily -eq 'InterNetwork' -and -not $_.ToString().StartsWith('169.254') }
    foreach ($ip in $ips) { Write-Host "  Celular (mesma rede): http://${ip}:$porta/prazo-certo/mobile/" -ForegroundColor Green }
} else {
    Write-Host "  Prazo Certo mobile:   ${prefixo}prazo-certo/mobile/"
}
Write-Host ''
if (-not $NaoAbrirNavegador) { Start-Process ($prefixo + $Abrir) }

try {
    while ($listener.IsListening) {
        # GetContextAsync + Wait com timeout para que Ctrl+C consiga encerrar o processo.
        $pendente = $listener.GetContextAsync()
        while (-not $pendente.Wait(500)) { }
        $ctx = $pendente.Result
        $inicio = Get-Date
        try {
            Invoke-Rota $ctx
        } catch {
            Write-Host "  ERRO $($ctx.Request.Url.AbsolutePath): $($_.Exception.Message)" -ForegroundColor Red
            try { Send-Json $ctx 500 @{ erro = $_.Exception.Message } } catch { }
        } finally {
            try { $ctx.Response.Close() } catch { }
        }
        if ($ctx.Request.Url.AbsolutePath -ne '/api/sincronizar/status') {
            $ms = [int]((Get-Date) - $inicio).TotalMilliseconds
            Write-Host ("  {0} {1} {2} ({3} ms)" -f (Get-Date -Format 'HH:mm:ss'), $ctx.Request.HttpMethod, $ctx.Request.Url.PathAndQuery, $ms)
        }
    }
} finally {
    $listener.Stop()
    $listener.Close()
}
