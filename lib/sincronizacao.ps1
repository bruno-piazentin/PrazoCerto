# Sincronizacao do cadastro de produtos de uma unidade. Roda em um runspace separado do servidor HTTP
# e reporta o andamento em $Estado (hashtable sincronizada lida pela rota /api/sincronizar/status).
#
# Fase 1: pagina /v3.2/produtounidade/listaprodutos/{lastID}/unidade/{CNPJ}/detalhado para obter os codigos.
# Fase 2: consulta /v3.2/produtounidade/{codigo}/unidade/{CNPJ}/detalhado/estoque de cada produto, em paralelo.
param($Estado, $Cfg, $Raiz, $Cnpj)

$ErrorActionPreference = 'Stop'
$LibErp = Get-Content (Join-Path $Raiz 'lib\erp.ps1') -Raw -Encoding UTF8
. ([scriptblock]::Create($LibErp))

$Trabalhador = {
    param($LibErp, $Cfg, $Cnpj, $Codigos, $Resultados, $Progresso, $Erros, $Falhas, $Indice, $TotalTrabalhadores)
    $ErrorActionPreference = 'Stop'
    . ([scriptblock]::Create($LibErp))
    $sessao = New-ErpSessao $Cfg
    for ($i = $Indice; $i -lt $Codigos.Count; $i += $TotalTrabalhadores) {
        $codigo = $Codigos[$i]
        $motivo = $null
        foreach ($tentativa in 1..2) {
            try {
                $obj = Get-ErpDados $sessao "/v3.2/produtounidade/$codigo/unidade/$Cnpj/detalhado/estoque"
                $p = @($obj.response.produtos)
                if ($p.Count -gt 0) { $Resultados[$i] = ConvertTo-ProdutoGrade $p[0] }
                else { $motivo = 'ERP nao retornou o produto' }
                break
            } catch {
                $motivo = $_.Exception.Message
            }
        }
        if (-not $Resultados[$i]) {
            $Erros[$Indice]++
            $Falhas.Add("$codigo - $motivo")
        }
        $Progresso[$Indice]++
    }
}

$pool = $null
try {
    $sessao = New-ErpSessao $Cfg
    $Estado.fase = 'Autenticando no ERP'
    Connect-Erp $sessao

    # Fase 1 - listagem paginada (cada pagina retorna ate 100 produtos; fim = lista vazia).
    $Estado.fase = 'Listando produtos'
    $lista = New-Object System.Collections.Generic.List[object]
    $ultimo = 0
    do {
        $obj = Get-ErpDados $sessao "/v3.2/produtounidade/listaprodutos/$ultimo/unidade/$Cnpj/detalhado"
        $pagina = @($obj.response.produtos)
        foreach ($p in $pagina) { $lista.Add((ConvertTo-ProdutoGrade $p)) }
        if ($pagina.Count -gt 0) { $ultimo = $pagina[$pagina.Count - 1]['Codigo'] }
        $Estado.encontrados = $lista.Count
    } while ($pagina.Count -gt 0)

    # Fase 2 - estoque detalhado produto a produto.
    $Estado.fase = 'Consultando estoque detalhado'
    $total = $lista.Count
    $Estado.total = $total
    # Arrays criados com ::new() - New-Object os devolveria embrulhados em PSObject, o que quebra a serializacao JSON.
    $codigos = [object[]]::new($total)
    for ($i = 0; $i -lt $total; $i++) { $codigos[$i] = $lista[$i]['Codigo'] }

    $n = [Math]::Max(1, [int]$Cfg.sincronizacao.paralelismo)
    $resultados = [object[]]::new($total)
    $progresso = [int[]]::new($n)
    $erros = [int[]]::new($n)
    $falhas = New-Object 'System.Collections.Concurrent.ConcurrentBag[string]'
    $Estado.progresso = $progresso
    $Estado.errosPorTrabalhador = $erros

    $pool = [runspacefactory]::CreateRunspacePool(1, $n)
    $pool.Open()
    $tarefas = for ($w = 0; $w -lt $n; $w++) {
        $ps = [powershell]::Create()
        $ps.RunspacePool = $pool
        [void]$ps.AddScript($Trabalhador).AddArgument($LibErp).AddArgument($Cfg).AddArgument($Cnpj).AddArgument($codigos).AddArgument($resultados).AddArgument($progresso).AddArgument($erros).AddArgument($falhas).AddArgument($w).AddArgument($n)
        @{ PS = $ps; Handle = $ps.BeginInvoke() }
    }
    foreach ($t in $tarefas) { $t.PS.EndInvoke($t.Handle); $t.PS.Dispose() }

    # Produto que falhou no detalhe mantem os dados da listagem (sem nome do departamento).
    # BaseObject: o item gravado pelo runspace chega embrulhado em PSObject, que o JavaScriptSerializer nao aceita.
    $Estado.fase = 'Gravando cache local'
    $produtos = [object[]]::new($total)
    for ($i = 0; $i -lt $total; $i++) {
        $p = $resultados[$i]
        if (-not $p) { $p = $lista[$i] }
        $produtos[$i] = $p.PSObject.BaseObject
    }
    $totalErros = [int]($erros | Measure-Object -Sum).Sum
    $doc = @{
        cnpj           = [string]$Cnpj
        sincronizadoEm = (Get-Date).ToString('yyyy-MM-ddTHH:mm:ss')
        total          = [int]$total
        falhasDetalhe  = $totalErros
        falhas         = [string[]]$falhas.ToArray()
        produtos       = $produtos
    }
    $dirDados = Join-Path $Raiz 'dados'
    if (-not (Test-Path $dirDados)) { New-Item -ItemType Directory $dirDados | Out-Null }
    $destino = Join-Path $dirDados "produtos_$Cnpj.json"
    $temp = "$destino.tmp"
    [System.IO.File]::WriteAllText($temp, $Json.Serialize($doc), (New-Object System.Text.UTF8Encoding $false))
    Move-Item -Force $temp $destino

    $Estado.sucesso = $true
    $Estado.mensagem = "$total produtos sincronizados" + $(if ($totalErros) { " ($totalErros com falha no detalhe, mantidos com dados da listagem)" } else { '' })
} catch {
    $Estado.sucesso = $false
    $Estado.mensagem = "Erro na sincronizacao: $($_.Exception.Message)"
} finally {
    if ($pool) { $pool.Close(); $pool.Dispose() }
    $Estado.fase = 'Concluido'
    $Estado.fim = (Get-Date).ToString('yyyy-MM-ddTHH:mm:ss')
    $Estado.executando = $false
}
