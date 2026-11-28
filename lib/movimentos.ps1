# Movimentos do Prazo Certo (baixas, rebaixes e perdas automaticas), gravados em dados\pc_movimentos.json.
# Antes ficavam so na memoria do navegador; agora alimentam a tela Movimento e a aba Relatorios.
#
#   GET  /api/pc/movimentos            { movimentos: [...] } (mais recentes primeiro)
#   POST /api/pc/movimentos            { movimentos: [{ unidade, prodCod, desc, un, tipo, qtd, estoque, preco, origem, motivo,
#                                        custoCompra, precoCompra, usuario, auto, chave, validade, diasVencido }] } -> { movimentos: [gravados] }
#
# Perda automatica (auto = true): produto com estoque vencido ha mais dias do que o configurado ("Vencidos: considerar ate").
# A chave "unidade|produto|validade" impede gravar de novo a mesma perda: depois de baixado, o produto nao volta aos vencidos
# enquanto a validade for a mesma (estoque residual de quando a loja nao controlava validade). A baixa e so no Prazo Certo,
# nao altera o estoque do RP Info.

$MaxMovimentos = 50000
$TiposMovimento = @('Entrada', 'Saída', 'Perda', 'Ajuste', 'Rebaixa')

function Get-Movimentos {
    $doc = Read-Doc 'movimentos'
    $lista = [System.Collections.ArrayList]::new()
    if ($doc) { foreach ($m in @($doc['movimentos'])) { if ($m) { [void]$lista.Add($m) } } }
    $seq = 0; if ($doc) { $seq = [int]$doc['seq'] }
    return @{ seq = $seq; movimentos = $lista }
}

function Invoke-RotaMovimentos($Ctx, [string]$Caminho, [string]$Metodo) {
    if ($Caminho -eq '/api/pc/movimentos' -and $Metodo -eq 'GET') {
        $doc = Get-Movimentos
        return Send-Json $Ctx 200 @{ movimentos = $doc.movimentos.ToArray() }
    }

    if ($Caminho -eq '/api/pc/movimentos' -and $Metodo -eq 'POST') {
        $corpo = Read-CorpoJson $Ctx
        $doc = Get-Movimentos
        $chaves = New-Object 'System.Collections.Generic.HashSet[string]'
        foreach ($m in $doc.movimentos) { if ([string]$m['chave']) { [void]$chaves.Add([string]$m['chave']) } }
        $agora = Get-Date
        $novos = [System.Collections.ArrayList]::new()
        foreach ($i in @($corpo['movimentos'])) {
            if (-not $i) { continue }
            $un = [string]$i['unidade']; $cod = [string]$i['prodCod']; $tipo = [string]$i['tipo']
            if (-not ($un -match '^\d{1,6}$') -or -not ($cod -match '^\d{1,20}$')) { return Send-Json $Ctx 400 @{ erro = 'Unidade ou produto inválido no movimento.' } }
            if ($TiposMovimento -notcontains $tipo) { return Send-Json $Ctx 400 @{ erro = "Tipo de movimento inválido: $tipo" } }
            $chave = [string]$i['chave']
            if ($chave) { if (-not $chaves.Add($chave)) { continue } }
            $doc.seq++
            $m = @{
                id = [int]$doc.seq; data = $agora.ToString('yyyy-MM-dd'); hora = $agora.ToString('HH:mm')
                unidade = $un; prodCod = $cod; desc = [string]$i['desc']; un = [string]$i['un']; tipo = $tipo
                qtd = [double]$i['qtd']; estoque = [double]$i['estoque']; preco = [double]$i['preco']
                custoCompra = [double]$i['custoCompra']; precoCompra = [double]$i['precoCompra']
                origem = [string]$i['origem']; motivo = [string]$i['motivo']; usuario = [string]$i['usuario']
                auto = [bool]$i['auto']; chave = $chave; validade = [string]$i['validade']; diasVencido = [int]$i['diasVencido']
                rebaixeId = [int]$i['rebaixeId']
            }
            $doc.movimentos.Insert(0, $m)
            [void]$novos.Add($m)
        }
        if ($novos.Count) {
            while ($doc.movimentos.Count -gt $MaxMovimentos) { $doc.movimentos.RemoveAt($doc.movimentos.Count - 1) }
            Save-Doc 'movimentos' @{ seq = [int]$doc.seq; movimentos = $doc.movimentos.ToArray() }
        }
        return Send-Json $Ctx 200 @{ movimentos = $novos.ToArray() }
    }

    return Send-Json $Ctx 404 @{ erro = 'Rota nao encontrada' }
}
