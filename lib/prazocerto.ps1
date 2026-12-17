# Sincronizacao do Prazo Certo. Roda em um runspace separado do servidor HTTP e grava cada tabela
# importada em dados\pc_<nome>.json, lido pela tela via /api/pc/dados/<nome>.
# O andamento fica em $Estado (hashtable sincronizada lida por /api/pc/sincronizar/status).
#
# Observacao sobre PowerShell 5.1: valores vindos de funcoes/pipeline ficam embrulhados em PSObject e
# quebram o JavaScriptSerializer. Por isso os registros sao montados com literais @{} e casts explicitos.
param($Estado, $Cfg, $Raiz, $Tipos)

$ErrorActionPreference = 'Stop'
$LibErp = Get-Content (Join-Path $Raiz 'lib\erp.ps1') -Raw -Encoding UTF8
. ([scriptblock]::Create($LibErp))

$DirDados = Join-Path $Raiz 'dados'
if (-not (Test-Path $DirDados)) { New-Item -ItemType Directory $DirDados | Out-Null }
$Utf8 = New-Object System.Text.UTF8Encoding $false

$MesesValidade = 12
if ($Cfg.PSObject.Properties['prazoCerto'] -and $Cfg.prazoCerto.mesesValidade) { $MesesValidade = [int]$Cfg.prazoCerto.mesesValidade }

function Save-Pc([string]$Nome, $Obj) {
    $destino = Join-Path $DirDados "pc_$Nome.json"
    [System.IO.File]::WriteAllText("$destino.tmp", $Json.Serialize($Obj), $Utf8)
    Move-Item -Force "$destino.tmp" $destino
}

function Read-Pc([string]$Nome) {
    $arq = Join-Path $DirDados "pc_$Nome.json"
    if (Test-Path $arq) { return $Json.DeserializeObject([System.IO.File]::ReadAllText($arq, $Utf8)) }
    return $null
}

# 'dd/MM/yyyy' ou 'dd-MM-yyyy' -> 'yyyy-MM-dd' ('' se vazio ou invalido).
function ConvertTo-Iso([string]$Data) {
    if ($Data -match '^(\d{2})[/-](\d{2})[/-](\d{4})') { return "$($Matches[3])-$($Matches[2])-$($Matches[1])" }
    return ''
}

function Set-Etapa([string]$Etapa, [string]$Detalhe = '') {
    $Estado.etapa = $Etapa
    $Estado.detalhe = $Detalhe
}

# Percorre uma rota paginada por "ultimo codigo lido" ({0} no caminho), chamando $PorItem para cada registro.
function Invoke-Paginado([string]$Caminho, [string]$Campo, [string]$Chave, [scriptblock]$PorItem) {
    $ultimo = 0
    do {
        $obj = Get-ErpDados $script:sessao ($Caminho -f $ultimo)
        $pagina = @($obj.response[$Campo])
        foreach ($item in $pagina) { & $PorItem $item }
        if ($pagina.Count -gt 0) { $ultimo = $pagina[$pagina.Count - 1][$Chave] }
    } while ($pagina.Count -gt 0)
}

function Get-UnidadesErp {
    if ($script:unidades) { return }
    $obj = Get-ErpDados $script:sessao '/v1.6/unidades'
    $lista = [System.Collections.Generic.List[object]]::new()
    foreach ($u in @($obj.response.content)) {
        $lista.Add(@{
            cod = [string]$u['codigo']; nome = [string]$u['nome']; nomeReduzido = [string]$u['nomeReduzido']
            cnpj = [string]$u['cnpj']; ie = [string]$u['inscEstadual']; cep = [string]$u['cep']
            endereco = [string]$u['endereco']; bairro = [string]$u['bairro']
            cidade = [string]$u['municipio']; uf = [string]$u['uf']; telefone = [string]$u['fone']
        })
    }
    $script:unidades = $lista
}

# Executa uma etapa isolando falhas: um tipo com erro nao interrompe os demais.
# $Registrar = $false para tabelas buscadas so como apoio (ex.: departamentos para nomear produtos).
function Invoke-Etapa([string]$Nome, [bool]$Registrar, [scriptblock]$Acao) {
    Set-Etapa $Nome
    try {
        $script:qtd = 0
        & $Acao
        if ($Registrar) { $script:det.Add(@{ nome = $Nome; n = [int]$script:qtd }) }
    } catch {
        $msg = [string]$_.Exception.Message
        $script:falhas.Add("$Nome - $msg")
        $script:det.Add(@{ nome = $Nome; n = 0; erro = $msg })
    }
}

$inicio = Get-Date
$script:det = [System.Collections.Generic.List[object]]::new()
$script:falhas = [System.Collections.Generic.List[string]]::new()
$script:unidades = $null
$script:marcasProdutos = $null
$sel = @($Tipos)
$precisaClassificacao = $sel -contains 'produtos'

try {
    Set-Etapa 'Autenticando no ERP'
    $script:sessao = New-ErpSessao $Cfg
    Connect-Erp $script:sessao

    if ($sel -contains 'unidades') {
        Invoke-Etapa 'Unidades / Lojas' $true {
            Get-UnidadesErp
            Save-Pc 'unidades' $script:unidades
            $script:qtd = $script:unidades.Count
        }
    }

    if ($sel -contains 'departamentos' -or $precisaClassificacao) {
        Invoke-Etapa 'Departamentos' ($sel -contains 'departamentos') {
            $obj = Get-ErpDados $script:sessao '/v1.1/departamentos'
            $lista = [System.Collections.Generic.List[object]]::new()
            foreach ($d in @($obj.response.content)) { $lista.Add(@{ codigo = [string]$d['codigo']; descricao = [string]$d['descricao'] }) }
            Save-Pc 'departamentos' $lista
            $script:qtd = $lista.Count
        }
    }

    if ($sel -contains 'grupos' -or $precisaClassificacao) {
        Invoke-Etapa 'Grupos' ($sel -contains 'grupos') {
            $obj = Get-ErpDados $script:sessao '/v1.1/grupos'
            $lista = [System.Collections.Generic.List[object]]::new()
            foreach ($g in @($obj.response.content)) { $lista.Add(@{ codigo = [string]$g['codigo']; descricao = [string]$g['descricao']; dpto = [string]$g['dpto_codigo'] }) }
            Save-Pc 'grupos' $lista
            $script:qtd = $lista.Count
        }
    }

    if ($sel -contains 'fornecedores') {
        Invoke-Etapa 'Fornecedores' $true {
            $script:lista = [System.Collections.Generic.List[object]]::new()
            Invoke-Paginado '/v1.5/fornecedor/listaFornecedores/lastid/{0}' 'fornecedores' 'codigo' {
                param($f)
                $script:lista.Add(@{ cod = [string]$f['codigo']; nome = [string]$f['nome']; razao = [string]$f['razaoSocial']; cnpj = [string]$f['cnpj']; status = [string]$f['status'] })
                if ($script:lista.Count % 500 -eq 0) { $Estado.detalhe = "$($script:lista.Count) fornecedores" }
            }
            Save-Pc 'fornecedores' $script:lista
            $script:qtd = $script:lista.Count
        }
    }

    if ($sel -contains 'cidades') {
        Invoke-Etapa 'Cidades / CEPs' $true {
            $script:lista = [System.Collections.Generic.List[object]]::new()
            Invoke-Paginado '/v1.2/cidades/{0}' 'content' 'codigo' {
                param($c)
                $script:lista.Add(@{ codigo = [string]$c['codigo']; ibge = [string]$c['codigoIBGE']; descricao = [string]$c['descricao']; uf = [string]$c['uf'] })
            }
            Save-Pc 'cidades' $script:lista
            $script:qtd = $script:lista.Count
        }
    }

    if ($sel -contains 'produtos') {
        # Departamentos marcados em Configuracoes como "nao importar" (dados\pc_config.json, depsExcluidos).
        $script:depsFora = New-Object 'System.Collections.Generic.HashSet[string]'
        $pref = Read-Pc 'config'
        if ($pref -and $pref['depsExcluidos']) { foreach ($d in @($pref['depsExcluidos'])) { if ([string]$d) { [void]$script:depsFora.Add(([string]$d).Trim()) } } }

        # Embalagem de venda: campo EMB da tabela PRODUTOS (/v2.0/produto/listaprodutos). O TipoEmbalagem da
        # listagem por unidade vem da PRODUN (embalagem de compra, ex.: CX com 12) e fazia produto unitario
        # aparecer em caixa. Se a rota falhar, fica a embalagem da PRODUN, como antes.
        Invoke-Etapa 'Embalagens (tabela de produtos)' $false {
            $script:embProd = [System.Collections.Generic.Dictionary[string,object]]::new()
            Invoke-Paginado '/v2.0/produto/listaprodutos/{0}' 'produtos' 'codigo' {
                param($p)
                $e = ([string]$p['embalagem']).Trim()
                if ($e) { $script:embProd[[string]$p['codigo']] = [object[]]@($e, $p['quantidadeEmbalagem']) }
                if ($script:embProd.Count % 2000 -eq 0) { $Estado.detalhe = "$($script:embProd.Count) embalagens" }
            }
        }
        if (-not $script:embProd) { $script:embProd = [System.Collections.Generic.Dictionary[string,object]]::new() }

        Invoke-Etapa 'Produtos e estoque' $true {
            Get-UnidadesErp
            $script:marcasProdutos = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
            foreach ($u in $script:unidades) {
                $script:lista = [System.Collections.Generic.List[object]]::new()
                $script:lojaAtual = $u.cod
                Invoke-Paginado ('/v3.2/produtounidade/listaprodutos/{0}/unidade/' + $u.cnpj + '/detalhado') 'produtos' 'Codigo' {
                    param($p)
                    if (-not $p['Ativo']) { return }
                    if ($script:depsFora.Count -and $script:depsFora.Contains(([string]$p['CodigoDepartamento']).Trim())) { return }
                    $marca = [string]$p['Marca']
                    if ($marca) { [void]$script:marcasProdutos.Add($marca.Trim()) }
                    $embc = [string]$p['TipoEmbalagem']; $qembc = $p['QuantidadeEmbalagem']
                    $emb = $embc; $qemb = $qembc
                    $ep = $null
                    if ($script:embProd.TryGetValue([string]$p['Codigo'], [ref]$ep)) { $emb = [string]$ep[0]; if ($ep[1]) { $qemb = $ep[1] } }
                    $script:lista.Add(@{
                        cod = [string]$p['Codigo']; ean = [string]$p['CodigoBarras']; desc = [string]$p['Descricao']; comp = [string]$p['Complemento']
                        marca = $marca; grupo = [string]$p['Grupo']; dep = [string]$p['CodigoDepartamento']
                        emb = $emb; qemb = $qemb; embc = $embc; qembc = $qembc; bal = [string]$p['Balanca']
                        est = $p['Estoque1']; preco = $p['Preco']; pc = $p['PrUltComp']; custo = $p['CustoCompra']
                        of = [string]$p['Oferta']; ofv = [string](ConvertTo-Iso ([string]$p['DataOferta'])); marc = [string]$p['Marcado']; forn = [string]$p['UltForn']
                        # Ultima compra pelo faturamento (nota fiscal): usada quando nao ha recebimento (recmerc) com validade.
                        dtuc = [string](ConvertTo-Iso ([string]$p['DtUltComp'])); quc = $p['QultComp']
                    })
                    if ($script:lista.Count % 500 -eq 0) { $Estado.detalhe = "Loja $($script:lojaAtual): $($script:lista.Count) produtos" }
                }
                Save-Pc "produtos_$($u.cnpj)" @{ cnpj = [string]$u.cnpj; unidade = [string]$u.cod; produtos = $script:lista }
                $script:qtd += $script:lista.Count
            }
        }
    }

    if ($sel -contains 'marcas') {
        Invoke-Etapa 'Marcas' $true {
            # /v1.0/produto/marcas nao existe nesta versao do ERP; quando falhar, usa as marcas dos produtos.
            $origem = 'api'
            $marcas = [System.Collections.Generic.List[string]]::new()
            $r = Invoke-Erp $script:sessao '/v1.0/produto/marcas'
            $obj = $null
            try { $obj = $Json.DeserializeObject($r.Body) } catch { }
            if ($r.Status -eq 200 -and $obj -and $obj.response.status -eq 'ok') {
                foreach ($m in @($obj.response.content.marcas)) { $n = ([string]$m).TrimStart('*').Trim(); if ($n) { $marcas.Add($n) } }
            } else {
                $origem = 'produtos'
                $conjunto = $script:marcasProdutos
                if (-not $conjunto) {
                    Get-UnidadesErp
                    $conjunto = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
                    foreach ($u in $script:unidades) {
                        $doc = Read-Pc "produtos_$($u.cnpj)"
                        if ($doc) { foreach ($p in @($doc['produtos'])) { if ($p['marca']) { [void]$conjunto.Add(([string]$p['marca']).Trim()) } } }
                    }
                }
                foreach ($m in $conjunto) { $marcas.Add($m) }
            }
            $marcas.Sort([StringComparer]::CurrentCultureIgnoreCase)
            Save-Pc 'marcas' @{ origem = $origem; marcas = $marcas.ToArray() }
            $script:qtd = $marcas.Count
        }
    }

    if ($sel -contains 'validades') {
        Invoke-Etapa 'Validades das compras' $true {
            Get-UnidadesErp
            $de = (Get-Date).AddMonths(-$MesesValidade).ToString('dd-MM-yyyy')
            $ate = (Get-Date).ToString('dd-MM-yyyy')
            foreach ($u in $script:unidades) {
                # Por produto guarda [ultima, penultima] compra: [quantidade, validade, data de entrada, fornecedor].
                $script:porProduto = [System.Collections.Generic.Dictionary[string,object]]::new()
                $script:lidos = 0
                $script:lojaAtual = $u.cod
                Invoke-Paginado ("/v1.0/recmerc/{0}?dataInicial=$de&dataFinal=$ate&unidade=$($u.cod)&hasValidade=true") 'content' 'codigo' {
                    param($r)
                    $script:lidos++
                    if ($script:lidos % 1000 -eq 0) { $Estado.detalhe = "Loja $($script:lojaAtual): $($script:lidos) recebimentos" }
                    if ([string]$r['status'] -eq 'C') { return }
                    $validade = [string](ConvertTo-Iso ([string]$r['validade']))
                    if (-not $validade) { return }
                    $novo = [object[]]@($r['qtde'], $validade, [string](ConvertTo-Iso ([string]$r['data'])), [string]$r['codEntidade'])
                    $cod = [string]$r['prod_Codigo']
                    $atual = $null
                    if ($script:porProduto.TryGetValue($cod, [ref]$atual)) {
                        if ($novo[2] -ge $atual[0][2]) { $script:porProduto[$cod] = [object[]]@($novo, $atual[0]) }
                        elseif ($null -eq $atual[1] -or $novo[2] -ge $atual[1][2]) { $script:porProduto[$cod] = [object[]]@($atual[0], $novo) }
                    } else {
                        $script:porProduto[$cod] = [object[]]@($novo, $null)
                    }
                }
                Save-Pc "validades_$($u.cnpj)" @{ cnpj = [string]$u.cnpj; unidade = [string]$u.cod; de = $de; ate = $ate; produtos = $script:porProduto }
                $script:qtd += $script:porProduto.Count
            }
        }
    }
} catch {
    $script:falhas.Add("Autenticacao - $($_.Exception.Message)")
} finally {
    $total = 0
    foreach ($d in $script:det) { $total += [int]$d['n'] }
    $comErro = @($script:det | Where-Object { $_['erro'] }).Count
    if ($script:falhas.Count -eq 0) { $status = 'Sucesso' }
    elseif ($script:det.Count -gt $comErro) { $status = 'Parcial' }
    else { $status = 'Falha' }

    $duracao = ((Get-Date) - $inicio).TotalSeconds.ToString('0.0', [Globalization.CultureInfo]'pt-BR') + ' s'
    $registro = @{
        data = (Get-Date).ToString('yyyy-MM-dd'); hora = (Get-Date).ToString('HH:mm'); dur = $duracao
        regs = [int]$total; det = $script:det.ToArray(); status = $status; erros = $script:falhas.ToArray()
    }
    try {
        $historico = [System.Collections.Generic.List[object]]::new()
        $historico.Add($registro)
        $anterior = Read-Pc 'historico'
        if ($anterior) { foreach ($h in @($anterior)) { if ($historico.Count -lt 30) { $historico.Add($h) } } }
        Save-Pc 'historico' $historico
    } catch { }

    $Estado.sucesso = ($status -eq 'Sucesso')
    if ($status -eq 'Sucesso') { $Estado.mensagem = "Sincronizacao concluida: $total registros." }
    elseif ($status -eq 'Parcial') { $Estado.mensagem = "Sincronizacao parcial: $total registros. Falhas: $($script:falhas -join ' | ')" }
    else { $Estado.mensagem = "Sincronizacao falhou: $($script:falhas -join ' | ')" }
    $Estado.etapa = 'Concluido'
    $Estado.detalhe = ''
    $Estado.fim = (Get-Date).ToString('yyyy-MM-ddTHH:mm:ss')
    $Estado.executando = $false
}
