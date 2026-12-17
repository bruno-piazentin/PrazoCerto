# Sugestão de rebaixe: o operador ou o gerente da loja lança no celular os produtos que precisam de rebaixe
# (quantidade, validade, lote e valor sugerido). Na versão web, em Movimento > Sugestões de rebaixe, quem tem
# acesso ao rebaixe decide item a item, pode mudar quantidade, validade e preço, e o rebaixe vai ao RP Info
# pelo mesmo caminho do rebaixe comum (New-Rebaixe em lib/rebaixe.ps1). Gravado em dados\pc_sugestoes.json.
#
# Celular (cabecalho X-Token, permissao mobileSugestao):
#   GET  /api/pc/m/sugestoes                 sugestoes do usuario (mais recentes primeiro)
#   POST /api/pc/m/sugestoes                 { idLocal, unidade, observacao, itens:[{ cod, q, validade, lote, preco }] }
#                                            -> { sugestao }; reenviar o mesmo idLocal devolve a ja gravada
# Versao web:
#   GET  /api/pc/sugestoes                   todas as sugestoes
#   POST /api/pc/sugestoes/{id}/resolver     { usuario, motivo, resposta, itens:[{ n, rebaixar, q, preco, validade }] }
#                                            -> { sugestao, rebaixe }; sem item a rebaixar, a sugestao fica Recusada
#
# Situacao da sugestao: Pendente -> Atendida (ao menos um item rebaixado) ou Recusada (nenhum).
# Situacao do item: pendente -> rebaixado | recusado.

$MaxSugestoes = 2000

function Get-Sugestoes {
    $doc = Read-Doc 'sugestoes'
    $lista = [System.Collections.ArrayList]::new()
    if ($doc) { foreach ($s in @($doc['sugestoes'])) { if ($s) { [void]$lista.Add($s) } } }
    $seq = 0; if ($doc) { $seq = [int]$doc['seq'] }
    return @{ seq = $seq; sugestoes = $lista }
}

function Save-Sugestoes($Doc) {
    while ($Doc.sugestoes.Count -gt $MaxSugestoes) { $Doc.sugestoes.RemoveAt($Doc.sugestoes.Count - 1) }
    Save-Doc 'sugestoes' @{ seq = [int]$Doc.seq; sugestoes = $Doc.sugestoes.ToArray() }
}

# Usuarios gravados antes desta opcao nao tem o campo: valem pelo acesso ao celular.
function Test-PodeSugerir($U) {
    if (@($U.Keys) -contains 'mobileSugestao') { return [bool]$U['mobileSugestao'] }
    return [bool]$U['mobile']
}

# "Alterar preço de venda na sugestão" (cadastro de usuário). Usuário gravado antes da opção continua alterando.
function Test-AlteraPrecoSugestao($U) {
    if (@($U.Keys) -contains 'alterarPrecoSugestao') { return [bool]$U['alterarPrecoSugestao'] }
    return $true
}

function Find-Sugestao($Doc, [int]$Id) {
    foreach ($s in $Doc.sugestoes) { if ([int]$s['id'] -eq $Id) { return $s } }
    return $null
}

function Invoke-RotaSugestoesMobile($Ctx, [string]$Caminho, [string]$Metodo, $U, $Acesso) {
    if (-not (Test-PodeSugerir $U)) { return Send-Json $Ctx 403 @{ erro = 'Sem permissão para sugestão de rebaixe.' } }

    if ($Metodo -eq 'GET') {
        $doc = Get-Sugestoes
        $minhas = [System.Collections.ArrayList]::new()
        foreach ($s in $doc.sugestoes) {
            if ([string]$s['usuario'] -eq [string]$U['usuario']) { [void]$minhas.Add($s); if ($minhas.Count -ge 50) { break } }
        }
        return Send-Json $Ctx 200 @{ sugestoes = $minhas.ToArray() }
    }

    if ($Metodo -ne 'POST') { return Send-Json $Ctx 405 @{ erro = 'Metodo nao permitido' } }
    $corpo = Read-CorpoJson $Ctx
    $idLocal = ([string]$corpo['idLocal']).Trim()
    if (-not ($idLocal -match '^[A-Za-z0-9_-]{4,40}$')) { return Send-Json $Ctx 400 @{ erro = 'Identificação da sugestão inválida.' } }
    $un = [string]$corpo['unidade']
    if ($Acesso -notcontains $un) { return Send-Json $Ctx 403 @{ erro = 'Sem acesso a esta loja.' } }
    $chave = "$($U['usuario'])|$idLocal"
    $doc = Get-Sugestoes
    foreach ($s in $doc.sugestoes) { if ([string]$s['chave'] -eq $chave) { return Send-Json $Ctx 200 @{ sugestao = $s } } }

    $loja = Get-Unidade $un
    $cache = if ($loja) { Get-CacheLoja ([string]$loja['cnpj']) } else { $null }
    if (-not $cache) { return Send-Json $Ctx 404 @{ erro = 'Produtos desta loja ainda não sincronizados.' } }
    $hoje = (Get-Date).ToString('yyyy-MM-dd')
    # Sem "Alterar preço de venda na sugestão" o valor fica o preço de venda atual: quem decide na web define o novo preço.
    $alteraPreco = Test-AlteraPrecoSugestao $U
    $itens = [System.Collections.ArrayList]::new()
    foreach ($i in @($corpo['itens'])) {
        if (-not $i) { continue }
        $cod = [string]$i['cod']
        $p = $cache.porCod[$cod]
        if (-not $p) { return Send-Json $Ctx 400 @{ erro = "Produto $cod não encontrado nesta loja." } }
        $nome = [string]$p['desc']
        $q = [double]$i['q']; $preco = [math]::Round([double]$i['preco'], 2); $v = [string]$i['validade']; $lote = ([string]$i['lote']).Trim()
        $precoAtual = [double]$p['preco']
        if (-not $alteraPreco) { $preco = [math]::Round($precoAtual, 2) }
        if (-not ($q -gt 0)) { return Send-Json $Ctx 400 @{ erro = "Quantidade inválida em $nome." } }
        if (-not ($v -match '^\d{4}-\d{2}-\d{2}$')) { return Send-Json $Ctx 400 @{ erro = "Informe a validade de $nome." } }
        if ($v -lt $hoje) { return Send-Json $Ctx 400 @{ erro = "A validade de $nome já passou: o rebaixe só vale para validade de hoje em diante." } }
        if ($alteraPreco -and -not ($preco -gt 0)) { return Send-Json $Ctx 400 @{ erro = "Informe o valor sugerido de $nome." } }
        if ($alteraPreco -and $precoAtual -gt 0 -and $preco -ge $precoAtual) { return Send-Json $Ctx 400 @{ erro = "O valor sugerido de $nome precisa ser menor que o preço atual." } }
        if ($lote.Length -gt 20) { $lote = $lote.Substring(0, 20) }
        [void]$itens.Add(@{
            n = $itens.Count + 1; cod = $cod; ean = [string]$p['ean']; desc = $nome; un = (Get-UnProduto $p)
            q = $q; validade = $v; lote = $lote; precoSugerido = $preco; semPrecoSugerido = (-not $alteraPreco)
            precoAtual = $precoAtual; custo = [double]$p['custo']; estoque = [double]$p['est']
            situacao = 'pendente'; qRebaixe = $null; precoRebaixe = $null; validadeRebaixe = ''
        })
    }
    if (-not $itens.Count) { return Send-Json $Ctx 400 @{ erro = 'Lance ao menos um produto.' } }
    if ($itens.Count -gt 300) { return Send-Json $Ctx 400 @{ erro = 'Máximo de 300 produtos por sugestão.' } }
    $obs = ([string]$corpo['observacao']).Trim(); if ($obs.Length -gt 500) { $obs = $obs.Substring(0, 500) }
    $doc.seq++
    $s = @{
        id = [int]$doc.seq; chave = $chave; unidade = $un; usuario = [string]$U['usuario']; usuarioNome = [string]$U['nome']
        criadaEm = [string](Get-Agora); observacao = $obs; status = 'Pendente'; itens = $itens.ToArray()
        resolvidaEm = ''; resolvidaPor = ''; resposta = ''; rebaixeId = 0
    }
    $doc.sugestoes.Insert(0, $s)
    Save-Sugestoes $doc
    return Send-Json $Ctx 200 @{ sugestao = $s }
}

function Invoke-RotaSugestoes($Ctx, [string]$Caminho, [string]$Metodo) {
    if ($Caminho -eq '/api/pc/sugestoes' -and $Metodo -eq 'GET') {
        $doc = Get-Sugestoes
        return Send-Json $Ctx 200 @{ sugestoes = $doc.sugestoes.ToArray() }
    }

    if ($Caminho -match '^/api/pc/sugestoes/(\d+)/resolver$' -and $Metodo -eq 'POST') {
        $id = [int]$Matches[1]
        $corpo = Read-CorpoJson $Ctx
        $doc = Get-Sugestoes
        $s = Find-Sugestao $doc $id
        if (-not $s) { return Send-Json $Ctx 404 @{ erro = 'Sugestão não encontrada.' } }
        if ([string]$s['status'] -ne 'Pendente') { return Send-Json $Ctx 409 @{ erro = "Esta sugestão já foi $(([string]$s['status']).ToLower()) por $($s['resolvidaPor'])."; sugestao = $s } }

        $decisoes = @{}
        foreach ($d in @($corpo['itens'])) { if ($d) { $decisoes[[int]$d['n']] = $d } }
        $hoje = (Get-Date).ToString('yyyy-MM-dd')
        $paraRebaixe = [System.Collections.ArrayList]::new()
        foreach ($i in @($s['itens'])) {
            $d = $decisoes[[int]$i['n']]
            if (-not $d -or -not [bool]$d['rebaixar']) { continue }
            $item = @{
                cod = [string]$i['cod']; desc = [string]$i['desc']; un = [string]$i['un']
                q = [math]::Round([double]$d['q'], 3); preco = [math]::Round([double]$d['preco'], 2)
                precoAnt = [double]$i['precoAtual']; custo = [double]$i['custo']; validade = [string]$d['validade']
            }
            if ([double]$d['precoAnt'] -gt 0) { $item.precoAnt = [double]$d['precoAnt'] }
            if ([double]$d['custo'] -gt 0) { $item.custo = [double]$d['custo'] }
            $e = Test-ItemRebaixe $item $hoje
            if ($e) { return Send-Json $Ctx 400 @{ erro = "$($i['desc']): $e" } }
            if ($item.precoAnt -gt 0 -and $item.preco -ge $item.precoAnt) { return Send-Json $Ctx 400 @{ erro = "$($i['desc']): o novo preço precisa ser menor que o preço atual." } }
            [void]$paraRebaixe.Add(@{ n = [int]$i['n']; item = $item })
        }
        $motivo = ([string]$corpo['motivo']).Trim()
        if ($paraRebaixe.Count -and -not $motivo) { return Send-Json $Ctx 400 @{ erro = 'Selecione o motivo da rebaixa.' } }
        $usuario = [string]$corpo['usuario']

        $r = $null
        if ($paraRebaixe.Count) {
            $itensRb = [System.Collections.ArrayList]::new()
            foreach ($x in $paraRebaixe) { [void]$itensRb.Add($x.item) }
            $r = New-Rebaixe ([string]$s['unidade']) $itensRb.ToArray() $motivo $usuario $id
        }
        $porN = @{}; foreach ($x in $paraRebaixe) { $porN[$x.n] = $x.item }
        foreach ($i in @($s['itens'])) {
            $x = $porN[[int]$i['n']]
            if ($x) { $i['situacao'] = 'rebaixado'; $i['qRebaixe'] = $x.q; $i['precoRebaixe'] = $x.preco; $i['validadeRebaixe'] = $x.validade }
            else { $i['situacao'] = 'recusado' }
        }
        $s['status'] = $(if ($r) { 'Atendida' } else { 'Recusada' })
        $s['resolvidaEm'] = [string](Get-Agora); $s['resolvidaPor'] = $usuario
        $resp = ([string]$corpo['resposta']).Trim(); if ($resp.Length -gt 500) { $resp = $resp.Substring(0, 500) }
        $s['resposta'] = $resp
        $s['rebaixeId'] = $(if ($r) { [int]$r['id'] } else { 0 })
        Save-Sugestoes $doc
        return Send-Json $Ctx 200 @{ sugestao = $s; rebaixe = $r }
    }

    return Send-Json $Ctx 404 @{ erro = 'Rota nao encontrada' }
}
