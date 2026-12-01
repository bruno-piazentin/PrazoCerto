# Dados compartilhados entre a versao web e o celular do Prazo Certo: usuarios, auditorias e marcacoes.
# Ficam em arquivos JSON na pasta dados/ ate a etapa do banco de dados (PostgreSQL).
#
#   GET  /api/pc/usuarios                     lista sem senha
#   POST /api/pc/usuarios                     { usuarios:[...] } (senha so quando informada; e gravada com hash)
#   POST /api/pc/login                        { usuario, senha, app } -> { usuario, token }
#   GET  /api/pc/auditorias[?so=rev]          { rev, tarefas }
#   POST /api/pc/auditorias                   { rev, tarefas } -> 409 se outro lado gravou antes (celular)
#   GET  /api/pc/marcacoes                    { "unidade|codigo": { marcado, usuario, data } }
#   POST /api/pc/marcacoes                    { unidade, cod, marcado, usuario }
# Celular (cabecalho X-Token devolvido no login):
#   GET  /api/pc/m/unidades
#   GET  /api/pc/m/produtos?un=&tipo=codigo|descricao&valor=
#   POST /api/pc/m/marcar                     { un, cod, marcado }  (usuario com "pode marcar para rebaixa")
#   GET/POST /api/pc/m/sugestoes              sugestao de rebaixe, ver lib/sugestoes.ps1
#   GET  /api/pc/m/auditorias                 auditorias abertas do usuario, sem a quantidade esperada
#   POST /api/pc/m/auditorias/{id}/aceitar    Aguardando contagem -> Contagem
#   POST /api/pc/m/auditorias/{id}/sincronizar { lancamentos:[{id,cod,q,v,lote,data,hora}] }

$Tokens = @{}
$CacheProd = @{}
$ST_AGUARDANDO = 'Aguardando contagem'
$ST_CONTAGEM = 'Contagem'

function Get-ArqPc([string]$Nome) { Join-Path $Raiz "dados\pc_$Nome.json" }

# Itens vindos de pipeline chegam embrulhados em PSObject, que o JavaScriptSerializer nao serializa.
function ConvertTo-Lista($Itens) {
    $r = [System.Collections.ArrayList]::new()
    foreach ($i in @($Itens)) { if ($null -ne $i) { [void]$r.Add($i.PSObject.BaseObject) } }
    return , $r.ToArray()
}

function Read-Doc([string]$Nome) {
    $arq = Get-ArqPc $Nome
    if (-not (Test-Path $arq)) { return $null }
    return $Json.DeserializeObject([System.IO.File]::ReadAllText($arq, $Utf8SemBom))
}

function Save-Doc([string]$Nome, $Obj) {
    $dir = Join-Path $Raiz 'dados'
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory $dir | Out-Null }
    $arq = Get-ArqPc $Nome
    [System.IO.File]::WriteAllText("$arq.tmp", $Json.Serialize($Obj), $Utf8SemBom)
    Move-Item -Force "$arq.tmp" $arq
}

function Get-HashSenha([string]$Senha, [string]$Sal) {
    $kdf = New-Object System.Security.Cryptography.Rfc2898DeriveBytes($Senha, [Convert]::FromBase64String($Sal), 20000)
    return [Convert]::ToBase64String($kdf.GetBytes(32))
}

function New-Sal {
    $b = New-Object byte[] 16
    [System.Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($b)
    return [Convert]::ToBase64String($b)
}

# Campos do usuario que podem sair do servidor (nunca hash nem sal).
function Get-UsuarioPublico($u) {
    $r = @{}
    foreach ($k in $u.Keys) { if ($k -ne 'senhaHash' -and $k -ne 'sal' -and $k -ne 'senha') { $r[$k] = $u[$k] } }
    $r['temSenha'] = [bool]$u['senhaHash']
    return $r
}

# Devolve os usuarios no pipeline (um por item); quem precisa de array usa @(Get-Usuarios).
function Get-Usuarios {
    $doc = Read-Doc 'usuarios'
    if ($doc) { $doc['usuarios'] }
}

function Get-UsuarioToken($Ctx) {
    $tk = [string]$Ctx.Request.Headers['X-Token']
    if (-not $tk -or -not $script:Tokens.ContainsKey($tk)) { return $null }
    $s = $script:Tokens[$tk]
    if ((Get-Date) -gt $s.expira) { $script:Tokens.Remove($tk); return $null }
    # Relido a cada chamada: inativacao ou mudanca de permissao vale na hora.
    $u = Get-Usuarios | Where-Object { $_['usuario'] -eq $s.usuario } | Select-Object -First 1
    if (-not $u -or -not $u['ativo'] -or -not $u['mobile']) { return $null }
    return $u
}

function Get-Auditorias {
    $doc = Read-Doc 'auditorias'
    if (-not $doc) { return @{ rev = 0; tarefas = [object[]]::new(0) } }
    return $doc
}

function Get-Unidade([string]$Cod) {
    $doc = Read-Doc 'unidades'
    return @($doc) | Where-Object { [string]$_['cod'] -eq $Cod } | Select-Object -First 1
}

function Get-Fim($t) {
    $hora = [string]$t['horaCorte']; if (-not $hora) { $hora = '23:59' }
    return "$($t['prazo']) $hora"
}

function Test-Aberta($t) { $t['status'] -eq $ST_AGUARDANDO -or $t['status'] -eq $ST_CONTAGEM }

# Produtos e validades da loja (cache da sincronizacao), mantidos em memoria ate o arquivo mudar.
function Get-CacheLoja([string]$Cnpj) {
    $arq = Get-ArqPc "produtos_$Cnpj"
    if (-not (Test-Path $arq)) { return $null }
    $arqV = Get-ArqPc "validades_$Cnpj"
    $marca = "$((Get-Item $arq).LastWriteTimeUtc.Ticks)|$(if (Test-Path $arqV) { (Get-Item $arqV).LastWriteTimeUtc.Ticks })"
    $c = $script:CacheProd[$Cnpj]
    if ($c -and $c.marca -eq $marca) { return $c }
    $doc = $Json.DeserializeObject([System.IO.File]::ReadAllText($arq, $Utf8SemBom))
    $porCod = @{}; $porEan = @{}; $busca = [System.Collections.ArrayList]::new()
    foreach ($p in $doc['produtos']) {
        $porCod[[string]$p['cod']] = $p
        [void]$busca.Add((Remove-Acento "$($p['desc']) $($p['comp']) $($p['marca']) $($p['cod'])"))
        $e = ([string]$p['ean']).TrimStart('0')
        if ($e -and -not $porEan.ContainsKey($e)) { $porEan[$e] = $p }
    }
    $val = @{}
    if (Test-Path $arqV) { $dv = $Json.DeserializeObject([System.IO.File]::ReadAllText($arqV, $Utf8SemBom)); if ($dv['produtos']) { $val = $dv['produtos'] } }
    $c = @{ marca = $marca; lista = $doc['produtos']; busca = $busca; porCod = $porCod; porEan = $porEan; val = $val }
    $script:CacheProd[$Cnpj] = $c
    return $c
}

function Get-UnProduto($p) {
    switch ([string]$p['bal']) { 'P' { return 'KG' } 'U' { return 'UN' } }
    $e = ([string]$p['emb']).Trim(); if ($e) { return $e } else { return 'UN' }
}

function Remove-Acento([string]$s) {
    $n = $s.Normalize([Text.NormalizationForm]::FormD)
    return ([regex]::Replace($n, '\p{Mn}', '')).ToLowerInvariant()
}

# Contagem as cegas: produto em auditoria aberta da loja nao mostra estoque no celular.
function Get-CodsEmAuditoria([string]$Un) {
    $set = @{}
    foreach ($t in @((Get-Auditorias)['tarefas'])) {
        if ((Test-Aberta $t) -and [string]$t['unidade'] -eq $Un) { foreach ($i in @($t['produtos'])) { $set[[string]$i['cod']] = $true } }
    }
    return $set
}

function ConvertTo-ProdutoMobile($p, $Cache, [string]$Un, $Ocultos, $Marc) {
    $cod = [string]$p['cod']
    $compras = [System.Collections.ArrayList]::new()
    $v = $Cache.val[$cod]
    if ($v) { foreach ($x in @($v)) { [void]$compras.Add(@{ q = $x[0]; v = $x[1]; data = $x[2]; origem = 'rec' }) } }
    if (-not $compras.Count -and $p['dtuc']) { [void]$compras.Add(@{ q = $p['quc']; v = $null; data = $p['dtuc']; origem = 'nf' }) }
    $oculto = $Ocultos.ContainsKey($cod)
    $m = $Marc["$Un|$cod"]
    $marcado = if ($m) { [bool]$m['marcado'] } else { [string]$p['marc'] -eq 'S' }
    return @{
        cod = $cod; ean = [string]$p['ean']; desc = [string]$p['desc']; comp = [string]$p['comp']; marca = [string]$p['marca']
        un = (Get-UnProduto $p); emb = [string]$p['emb']; qemb = $p['qemb']; preco = $p['preco']
        oferta = ([string]$p['of'] -eq 'S'); vencOferta = [string]$p['ofv']
        estoque = $(if ($oculto) { $null } else { $p['est'] }); emAuditoria = $oculto
        compras = $compras.ToArray(); marcado = $marcado; controle = [bool]$v
    }
}

function Get-ResumoAuditoria($t, $Cache) {
    $itens = [System.Collections.ArrayList]::new()
    foreach ($i in @($t['produtos'])) {
        $cod = [string]$i['cod']
        $p = if ($Cache) { $Cache.porCod[$cod] } else { $null }
        [void]$itens.Add(@{
            cod = $cod; desc = $(if ($p) { [string]$p['desc'] } else { "Produto $cod" }); ean = $(if ($p) { [string]$p['ean'] } else { '' })
            un = $(if ($p) { Get-UnProduto $p } else { '' })
            exigeValidade = [bool]($t['pedirValidade'] -and $Cache -and $Cache.val[$cod])
            auditado = $i['auditado']; conferido = ($i['status'] -eq 'Conferido')
        })
    }
    $u = Get-Unidade ([string]$t['unidade'])
    $resp = Get-Usuarios | Where-Object { $_['usuario'] -eq $t['responsavel'] } | Select-Object -First 1
    return @{
        id = $t['id']; titulo = $t['titulo']; unidade = $t['unidade']; unidadeNome = $(if ($u) { [string]$u['nome'] } else { '' })
        criadaEm = $t['criadaEm']; prazo = $t['prazo']; horaCorte = $t['horaCorte']; status = $t['status']
        acumular = [bool]$t['acumular']; pedirValidade = [bool]$t['pedirValidade']
        responsavel = $t['responsavel']; responsavelNome = $(if ($resp) { [string]$resp['nome'] } else { [string]$t['responsavel'] })
        totalItens = $itens.Count; auditados = @($itens | Where-Object { $_.conferido }).Count; itens = $itens.ToArray()
    }
}

function Find-AuditoriaUsuario($Doc, [int]$Id, $U) {
    return @($Doc['tarefas']) | Where-Object { [int]$_['id'] -eq $Id -and $_['responsavel'] -eq $U['usuario'] } | Select-Object -First 1
}

# Mesmas regras de lancar() da versao web: uma coleta por validade/lote; na mesma validade e lote soma
# (acumular) ou substitui. Lancamento ja recebido (mesmo id) e ignorado, para o reenvio nao duplicar.
function Add-LancamentosMobile($t, $Lancs, $U, $Cache) {
    $aceitos = [System.Collections.ArrayList]::new(); $rejeitados = [System.Collections.ArrayList]::new(); $novos = 0
    $fim = Get-Fim $t
    foreach ($l in @($Lancs)) {
        $id = [string]$l['id']; $cod = [string]$l['cod']
        $it = @($t['produtos']) | Where-Object { [string]$_['cod'] -eq $cod } | Select-Object -First 1
        if (-not $it) { [void]$rejeitados.Add(@{ id = $id; motivo = 'Produto não está nesta auditoria' }); continue }
        $it = $it.PSObject.BaseObject
        $lanc = [System.Collections.ArrayList]::new(); foreach ($x in @($it['lanc'])) { if ($x) { [void]$lanc.Add($x) } }
        if (@($lanc | Where-Object { [string]$_['id'] -eq $id }).Count) { [void]$aceitos.Add($id); continue }
        $q = [double]$l['q']; $v = [string]$l['v']; $lote = ([string]$l['lote']).Trim()
        if ($q -lt 0) { [void]$rejeitados.Add(@{ id = $id; motivo = 'Quantidade inválida' }); continue }
        if ("$($l['data']) $($l['hora'])" -gt $fim) { [void]$rejeitados.Add(@{ id = $id; motivo = 'Lançado depois do horário de corte' }); continue }
        if ($t['pedirValidade'] -and $Cache -and $Cache.val[$cod] -and -not $v) { [void]$rejeitados.Add(@{ id = $id; motivo = 'Validade obrigatória' }); continue }
        if (-not $t['pedirValidade']) { $v = ''; $lote = '' }
        $chave = "$v|$($lote.ToUpper())"
        $reg = @{ id = $id; q = $q; v = $(if ($v) { $v } else { $null }); lote = $lote; data = [string]$l['data']; hora = [string]$l['hora']; usuario = $U['usuario']; origem = 'mobile' }
        $idx = -1
        for ($k = 0; $k -lt $lanc.Count; $k++) { if ("$($lanc[$k]['v'])|$(([string]$lanc[$k]['lote']).ToUpper())" -eq $chave) { $idx = $k; break } }
        if ($idx -lt 0) { [void]$lanc.Add($reg) }
        else {
            if ($t['acumular']) { $reg.q = [math]::Round([double]$lanc[$idx]['q'] + $q, 3) }
            $lanc[$idx] = $reg
        }
        if ($null -eq $it['estoqueNaContagem']) {
            $p = if ($Cache) { $Cache.porCod[$cod] } else { $null }
            $it['estoqueNaContagem'] = $(if ($p) { [double]$p['est'] } else { $q })
        }
        $it['lanc'] = $lanc.ToArray()
        $it['auditado'] = [math]::Round((@($lanc | ForEach-Object { [double]$_['q'] }) | Measure-Object -Sum).Sum, 3)
        $datas = @($lanc | ForEach-Object { [string]$_['v'] } | Where-Object { $_ } | Sort-Object)
        $it['validade'] = $(if ($datas.Count) { [string]$datas[0] } else { $null })   # [string]: saida do Sort-Object vem embrulhada
        $it['status'] = 'Conferido'; $it['aprovadoEm'] = $null
        [void]$aceitos.Add($id); $novos++
    }
    if ($novos -and $t['status'] -eq $ST_AGUARDANDO) { $t['status'] = $ST_CONTAGEM }
    return @{ aceitos = $aceitos.ToArray(); rejeitados = $rejeitados.ToArray(); novos = $novos }
}

function Save-Auditorias($Doc) {
    $Doc['rev'] = [int]$Doc['rev'] + 1
    Save-Doc 'auditorias' $Doc
}

function Invoke-RotaCompartilhada($Ctx, [string]$Caminho, [string]$Metodo) {
    $q = $Ctx.Request.QueryString

    if ($Caminho -eq '/api/pc/usuarios' -and $Metodo -eq 'GET') {
        $doc = Read-Doc 'usuarios'
        if (-not $doc) { return Send-Json $Ctx 200 @{ usuarios = $null } }
        $lista = ConvertTo-Lista (@($doc['usuarios']) | ForEach-Object { Get-UsuarioPublico $_ })
        return Send-Json $Ctx 200 @{ usuarios = $lista }
    }

    if ($Caminho -eq '/api/pc/usuarios' -and $Metodo -eq 'POST') {
        $corpo = Read-CorpoJson $Ctx
        $atuais = @{}; foreach ($u in (Get-Usuarios)) { $atuais[[string]$u['usuario']] = $u }
        $novos = [System.Collections.ArrayList]::new()
        foreach ($u in @($corpo['usuarios'])) {
            if (-not ([string]$u['usuario'])) { continue }
            $r = @{}; foreach ($k in $u.Keys) { if ($k -ne 'senha' -and $k -ne 'temSenha') { $r[$k] = $u[$k] } }
            $ant = $atuais[[string]$u['usuario']]
            if ([string]$u['senha']) { $r['sal'] = New-Sal; $r['senhaHash'] = Get-HashSenha ([string]$u['senha']) $r['sal'] }
            elseif ($ant) { $r['sal'] = $ant['sal']; $r['senhaHash'] = $ant['senhaHash'] }
            [void]$novos.Add($r)
        }
        Save-Doc 'usuarios' @{ usuarios = $novos.ToArray() }
        return Send-Json $Ctx 200 @{ ok = $true }
    }

    if ($Caminho -eq '/api/pc/login' -and $Metodo -eq 'POST') {
        $corpo = Read-CorpoJson $Ctx
        $k = ([string]$corpo['usuario']).Trim().ToLower()
        $u = Get-Usuarios | Where-Object { $_['usuario'] -eq $k -or ([string]$_['email']).ToLower() -eq $k } | Select-Object -First 1
        $ok = $u -and $u['senhaHash'] -and ((Get-HashSenha ([string]$corpo['senha']) $u['sal']) -eq $u['senhaHash'])
        if (-not $ok) { return Send-Json $Ctx 401 @{ erro = 'Usuário ou senha incorretos. Confira os dados e tente de novo.' } }
        if (-not $u['ativo']) { return Send-Json $Ctx 403 @{ erro = 'Este usuário está inativo. Peça a um administrador para reativá-lo.' } }
        $resp = @{ usuario = (Get-UsuarioPublico $u).PSObject.BaseObject }
        if ([string]$corpo['app'] -eq 'mobile') {
            if (-not $u['mobile']) { return Send-Json $Ctx 403 @{ erro = 'Este usuário não tem acesso à versão mobile. Peça a um administrador para liberar.' } }
            $tk = [guid]::NewGuid().ToString('N')
            $script:Tokens[$tk] = @{ usuario = [string]$u['usuario']; expira = (Get-Date).AddHours(12) }
            $resp['token'] = $tk
        }
        return Send-Json $Ctx 200 $resp
    }

    if ($Caminho -eq '/api/pc/auditorias' -and $Metodo -eq 'GET') {
        $doc = Get-Auditorias
        if ($q['so'] -eq 'rev') { return Send-Json $Ctx 200 @{ rev = [int]$doc['rev'] } }
        return Send-Json $Ctx 200 $doc
    }

    if ($Caminho -eq '/api/pc/auditorias' -and $Metodo -eq 'POST') {
        $corpo = Read-CorpoJson $Ctx
        $doc = Get-Auditorias
        if ([int]$corpo['rev'] -ne [int]$doc['rev']) { return Send-Json $Ctx 409 $doc }
        $novo = @{ rev = [int]$doc['rev']; tarefas = @($corpo['tarefas']) }
        Save-Auditorias $novo
        return Send-Json $Ctx 200 @{ rev = $novo['rev'] }
    }

    if ($Caminho -eq '/api/pc/marcacoes' -and $Metodo -eq 'GET') {
        $doc = Read-Doc 'marcacoes'; if (-not $doc) { $doc = @{} }
        return Send-Json $Ctx 200 $doc
    }

    if ($Caminho -eq '/api/pc/marcacoes' -and $Metodo -eq 'POST') {
        $corpo = Read-CorpoJson $Ctx
        Set-Marcacao ([string]$corpo['unidade']) ([string]$corpo['cod']) ([bool]$corpo['marcado']) ([string]$corpo['usuario']) 'web'
        return Send-Json $Ctx 200 @{ ok = $true }
    }

    return Send-Json $Ctx 405 @{ erro = 'Metodo nao permitido' }
}
$RotasCompartilhadas = @('/api/pc/usuarios', '/api/pc/login', '/api/pc/auditorias', '/api/pc/marcacoes')

function Set-Marcacao([string]$Un, [string]$Cod, [bool]$Marcado, [string]$Usuario, [string]$Origem) {
    $doc = Read-Doc 'marcacoes'; if (-not $doc) { $doc = @{} }
    $doc["$Un|$Cod"] = @{ marcado = $Marcado; usuario = $Usuario; origem = $Origem; data = (Get-Date).ToString('yyyy-MM-ddTHH:mm:ss') }
    Save-Doc 'marcacoes' $doc
}

# Teste de conexao da tela de configuracao do celular (sem login): so dados nao sensiveis.
function Get-StatusServidor {
    $ult = $null
    $h = Read-Doc 'historico'
    if ($h) { $ok = @($h) | Where-Object { $_['status'] -ne 'Falha' } | Select-Object -First 1; if ($ok) { $ult = "$(([string]$ok['data']).Split('-')[2..0] -join '/') $($ok['hora'])" } }
    $lojas = @(Get-ChildItem (Join-Path $Raiz 'dados') -Filter 'pc_produtos_*.json' -ErrorAction SilentlyContinue).Count
    return @{
        sistema = 'Prazo Certo'; versao = '1.0.0'; mensagem = 'Servidor Prazo Certo ativo'
        horaServidor = (Get-Date).ToString('dd/MM/yyyy HH:mm:ss'); lojasSincronizadas = $lojas
        ultimaSincronizacao = $ult; sessoesAtivas = $script:Tokens.Count
    }
}

function Invoke-RotaMobile($Ctx, [string]$Caminho, [string]$Metodo) {
    if ($Caminho -eq '/api/pc/m/status' -and $Metodo -eq 'GET') { return Send-Json $Ctx 200 (Get-StatusServidor) }
    $u = Get-UsuarioToken $Ctx
    if (-not $u) { return Send-Json $Ctx 401 @{ erro = 'Sessão expirada. Entre novamente.' } }
    $q = $Ctx.Request.QueryString
    $acesso = @($u['unidadesAcesso']); if (-not $acesso.Count) { $acesso = @($u['unidade']) }

    if ($Caminho -eq '/api/pc/m/unidades' -and $Metodo -eq 'GET') {
        $lista = ConvertTo-Lista (@(Read-Doc 'unidades') | Where-Object { $acesso -contains [string]$_['cod'] } | ForEach-Object { @{ cod = [string]$_['cod']; nome = [string]$_['nome'] } })
        return Send-Json $Ctx 200 @{ unidades = $lista }
    }

    if ($Caminho -eq '/api/pc/m/produtos' -and $Metodo -eq 'GET') {
        # A sugestao de rebaixe tambem pesquisa produto, mesmo sem a consulta liberada.
        if (-not $u['mobileConsulta'] -and -not (Test-PodeSugerir $u)) { return Send-Json $Ctx 403 @{ erro = 'Sem permissão para consultar produtos.' } }
        $un = [string]$q['un']
        if ($acesso -notcontains $un) { return Send-Json $Ctx 403 @{ erro = 'Sem acesso a esta loja.' } }
        $loja = Get-Unidade $un
        $cache = if ($loja) { Get-CacheLoja ([string]$loja['cnpj']) } else { $null }
        if (-not $cache) { return Send-Json $Ctx 404 @{ erro = 'Produtos desta loja ainda não sincronizados.' } }
        $valor = ([string]$q['valor']).Trim()
        if (-not $valor) { return Send-Json $Ctx 400 @{ erro = 'Informe o que pesquisar.' } }
        $achados = [System.Collections.ArrayList]::new()
        if ([string]$q['tipo'] -eq 'descricao') {
            $termos = @((Remove-Acento $valor) -split '\s+' | Where-Object { $_ })
            for ($i = 0; $i -lt $cache.busca.Count; $i++) {
                $d = $cache.busca[$i]
                $ok = $true; foreach ($t in $termos) { if (-not $d.Contains($t)) { $ok = $false; break } }
                if ($ok) { [void]$achados.Add($cache.lista[$i]); if ($achados.Count -ge 40) { break } }
            }
        } else {
            # Codigo de barras primeiro; depois o codigo interno.
            $p = $cache.porEan[$valor.TrimStart('0')]
            if (-not $p) { $p = $cache.porCod[$valor] }
            if ($p) { [void]$achados.Add($p) }
        }
        $ocultos = Get-CodsEmAuditoria $un
        $marc = Read-Doc 'marcacoes'; if (-not $marc) { $marc = @{} }
        return Send-Json $Ctx 200 @{ produtos = (ConvertTo-Lista ($achados | ForEach-Object { ConvertTo-ProdutoMobile $_ $cache $un $ocultos $marc })) }
    }

    if ($Caminho -eq '/api/pc/m/sugestoes') { return Invoke-RotaSugestoesMobile $Ctx $Caminho $Metodo $u $acesso }

    if ($Caminho -eq '/api/pc/m/marcar' -and $Metodo -eq 'POST') {
        if (-not $u['podeMarcar']) { return Send-Json $Ctx 403 @{ erro = 'Sem permissão para marcar produtos para rebaixa.' } }
        $corpo = Read-CorpoJson $Ctx
        if ($acesso -notcontains [string]$corpo['un']) { return Send-Json $Ctx 403 @{ erro = 'Sem acesso a esta loja.' } }
        Set-Marcacao ([string]$corpo['un']) ([string]$corpo['cod']) ([bool]$corpo['marcado']) ([string]$u['usuario']) 'mobile'
        return Send-Json $Ctx 200 @{ ok = $true }
    }

    if ($Caminho -eq '/api/pc/m/auditorias' -and $Metodo -eq 'GET') {
        if (-not $u['mobileAuditoria']) { return Send-Json $Ctx 403 @{ erro = 'Sem permissão para auditorias.' } }
        $doc = Get-Auditorias
        $lista = ConvertTo-Lista (@($doc['tarefas']) | Where-Object { $_['responsavel'] -eq $u['usuario'] -and (Test-Aberta $_) } | ForEach-Object {
            $loja = Get-Unidade ([string]$_['unidade'])
            Get-ResumoAuditoria $_ $(if ($loja) { Get-CacheLoja ([string]$loja['cnpj']) } else { $null })
        })
        return Send-Json $Ctx 200 @{ auditorias = $lista; agora = (Get-Date).ToString('yyyy-MM-dd HH:mm') }
    }

    if ($Caminho -match '^/api/pc/m/auditorias/(\d+)/(aceitar|sincronizar)$' -and $Metodo -eq 'POST') {
        if (-not $u['mobileAuditoria']) { return Send-Json $Ctx 403 @{ erro = 'Sem permissão para auditorias.' } }
        $id = [int]$Matches[1]; $acao = $Matches[2]
        $doc = Get-Auditorias
        $t = Find-AuditoriaUsuario $doc $id $u
        if (-not $t) { return Send-Json $Ctx 404 @{ erro = 'Auditoria não encontrada para este usuário.' } }
        if (-not (Test-Aberta $t)) { return Send-Json $Ctx 409 @{ erro = "Auditoria $($t['status'].ToLower()): não recebe mais lançamentos." } }
        $loja = Get-Unidade ([string]$t['unidade'])
        $cache = if ($loja) { Get-CacheLoja ([string]$loja['cnpj']) } else { $null }
        if ($acao -eq 'aceitar') {
            if ($t['status'] -eq $ST_AGUARDANDO) {
                $t['status'] = $ST_CONTAGEM; $t['aceitaEm'] = (Get-Date).ToString('yyyy-MM-dd HH:mm'); $t['aceitaPor'] = $u['usuario']
                Save-Auditorias $doc
            }
            return Send-Json $Ctx 200 @{ auditoria = (Get-ResumoAuditoria $t $cache).PSObject.BaseObject }
        }
        $corpo = Read-CorpoJson $Ctx
        $r = Add-LancamentosMobile $t.PSObject.BaseObject $corpo['lancamentos'] $u $cache
        if ($r.novos) { $t['sincronizadaEm'] = (Get-Date).ToString('yyyy-MM-dd HH:mm'); Save-Auditorias $doc }
        return Send-Json $Ctx 200 @{ aceitos = $r.aceitos; rejeitados = $r.rejeitados; auditoria = (Get-ResumoAuditoria $t $cache).PSObject.BaseObject }
    }

    return Send-Json $Ctx 404 @{ erro = 'Rota não encontrada' }
}
