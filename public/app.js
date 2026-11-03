'use strict';

const POR_PAGINA = 50;
const $ = (id) => document.getElementById(id);

const estado = {
  unidades: [],
  cnpj: '',
  produtos: [],
  filtrados: [],
  pagina: 1,
  ordem: { campo: 'Descricao', dir: 1 },
  timerStatus: null,
};

// ---------- formatação ----------
const fmtMoeda = new Intl.NumberFormat('pt-BR', { style: 'currency', currency: 'BRL' });
const fmtNum = new Intl.NumberFormat('pt-BR', { maximumFractionDigits: 3 });
const fmtInt = new Intl.NumberFormat('pt-BR');
const moeda = (v) => (v == null || v === '' ? '—' : fmtMoeda.format(v));
const num = (v) => (v == null || v === '' ? '—' : fmtNum.format(v));
const esc = (s) => String(s ?? '').replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
const normalizar = (s) => String(s ?? '').normalize('NFD').replace(/[̀-ͯ]/g, '').toLowerCase();
// Unidade: produtos de balança usam Balanca (P = pesável/KG, U = unitário/UN); os demais (N) usam a embalagem.
// O campo Funcao do ERP é a unidade do preço por unidade de medida da etiqueta, não a de venda.
const unidadeVenda = (p) => (p.Balanca === 'P' ? 'KG' : p.Balanca === 'U' ? 'UN' : (p.TipoEmbalagem || '').trim() || '—');
const dataHora =(iso) => (iso ? new Date(iso).toLocaleString('pt-BR') : '—');

async function api(url, opcoes) {
  const r = await fetch(url, opcoes);
  const dados = await r.json().catch(() => ({}));
  if (!r.ok && r.status !== 409) throw new Error(dados.erro || `Erro HTTP ${r.status}`);
  return { status: r.status, dados };
}

function aviso(texto, tipo) {
  const el = $('aviso');
  if (!texto) { el.hidden = true; return; }
  el.textContent = texto;
  el.className = `aviso ${tipo}`;
  el.hidden = false;
}

// ---------- unidades ----------
async function carregarUnidades() {
  try {
    const { dados } = await api('/api/unidades');
    estado.unidades = dados.unidades || [];
    const sel = $('unidade');
    sel.innerHTML = estado.unidades
      .map((u) => `<option value="${esc(u.cnpj)}">${esc(u.codigo)} - ${esc(u.nome)}</option>`)
      .join('');
    const salvo = localStorage.getItem('cnpj');
    if (salvo && estado.unidades.some((u) => u.cnpj === salvo)) sel.value = salvo;
    sel.disabled = false;
    $('btnSincronizar').disabled = false;
    await trocarUnidade();
  } catch (e) {
    $('unidade').innerHTML = '<option>Falha ao carregar</option>';
    aviso(`Não foi possível conectar ao ERP: ${e.message}`, 'erro');
  }
}

async function trocarUnidade() {
  estado.cnpj = $('unidade').value;
  try { localStorage.setItem('cnpj', estado.cnpj); } catch { /* armazenamento indisponível */ }
  await carregarProdutos();
}

// ---------- produtos (cache local) ----------
async function carregarProdutos() {
  $('linhas').innerHTML = '';
  mostrarVazio('Carregando produtos…');
  let dados;
  try {
    ({ dados } = await api(`/api/produtos?cnpj=${estado.cnpj}`));
  } catch (e) {
    mostrarVazio('');
    aviso(`Falha ao carregar os produtos: ${e.message}`, 'erro');
    return;
  }
  estado.produtos = (dados.produtos || []).map((p) => ({
    ...p,
    _busca: normalizar(`${p.Codigo} ${p.CodigoBarras} ${p.Descricao} ${p.Complemento} ${p.Marca}`),
    _depto: p.Departamento || (p.CodigoDepartamento ? `Depto ${p.CodigoDepartamento}` : ''),
    _un: unidadeVenda(p),
  }));
  $('ultimaSinc').textContent = dados.sincronizadoEm
    ? `${dataHora(dados.sincronizadoEm)} · ${fmtInt.format(dados.total)} produtos`
    : 'Nunca sincronizado';
  $('btnExportar').disabled = estado.produtos.length === 0;
  montarDepartamentos();
  atualizarKpis();
  aplicarFiltros();
}

function montarDepartamentos() {
  const deptos = [...new Set(estado.produtos.map((p) => p._depto).filter(Boolean))].sort((a, b) => a.localeCompare(b, 'pt-BR'));
  const sel = $('fDepto');
  const atual = sel.value;
  sel.innerHTML = '<option value="">Todos</option>' + deptos.map((d) => `<option>${esc(d)}</option>`).join('');
  if (deptos.includes(atual)) sel.value = atual;
}

function atualizarKpis() {
  const ps = estado.produtos;
  $('kpiTotal').textContent = fmtInt.format(ps.length);
  $('kpiAtivos').textContent = fmtInt.format(ps.filter((p) => p.Ativo).length);
  $('kpiOferta').textContent = fmtInt.format(ps.filter((p) => p.Oferta === 'S').length);
  $('kpiNegativo').textContent = fmtInt.format(ps.filter((p) => p.Estoque < 0).length);
}

// ---------- filtros, ordenação e paginação ----------
function aplicarFiltros() {
  const termos = normalizar($('busca').value).split(/\s+/).filter(Boolean);
  const depto = $('fDepto').value;
  const situacao = $('fSituacao').value;
  const est = $('fEstoque').value;

  estado.filtrados = estado.produtos.filter((p) => {
    if (termos.length && !termos.every((t) => p._busca.includes(t))) return false;
    if (depto && p._depto !== depto) return false;
    if (situacao === 'ativo' && !p.Ativo) return false;
    if (situacao === 'inativo' && p.Ativo) return false;
    if (situacao === 'oferta' && p.Oferta !== 'S') return false;
    if (est === 'positivo' && !(p.Estoque > 0)) return false;
    if (est === 'zerado' && p.Estoque !== 0) return false;
    if (est === 'negativo' && !(p.Estoque < 0)) return false;
    return true;
  });
  ordenar();
  estado.pagina = 1;
  renderizar();
}

function ordenar() {
  const { campo, dir } = estado.ordem;
  const chave = campo === 'Departamento' ? '_depto' : campo;
  estado.filtrados.sort((a, b) => {
    const x = a[chave], y = b[chave];
    if (typeof x === 'number' || typeof y === 'number') return ((x ?? -Infinity) - (y ?? -Infinity)) * dir;
    if (typeof x === 'boolean') return (Number(x) - Number(y)) * dir;
    return String(x ?? '').localeCompare(String(y ?? ''), 'pt-BR') * dir;
  });
  document.querySelectorAll('.tabela th').forEach((th) => {
    th.classList.toggle('asc', th.dataset.campo === campo && dir === 1);
    th.classList.toggle('desc', th.dataset.campo === campo && dir === -1);
  });
}

function mostrarVazio(texto) {
  $('vazio').textContent = texto;
  $('vazio').hidden = !texto;
}

function renderizar() {
  const total = estado.filtrados.length;
  const paginas = Math.max(1, Math.ceil(total / POR_PAGINA));
  estado.pagina = Math.min(estado.pagina, paginas);
  const inicio = (estado.pagina - 1) * POR_PAGINA;
  const itens = estado.filtrados.slice(inicio, inicio + POR_PAGINA);

  $('linhas').innerHTML = itens.map((p) => `
    <tr data-codigo="${p.Codigo}">
      <td class="num">${p.Codigo}</td>
      <td>${esc(p.CodigoBarras)}</td>
      <td class="col-desc" title="${esc(p.Descricao)} ${esc(p.Complemento)}">${esc(p.Descricao)}${p.Complemento ? `<small>${esc(p.Complemento)}</small>` : ''}</td>
      <td>${esc(p.Marca) || '<span class="mudo">—</span>'}</td>
      <td>${esc(p._depto) || '<span class="mudo">—</span>'}</td>
      <td>${esc(p._un)}</td>
      <td class="num">${moeda(p.Preco)}</td>
      <td class="num ${p.Estoque < 0 ? 'neg' : ''}">${num(p.Estoque)}</td>
      <td class="num">${moeda(p.CustoMedio)}</td>
      <td class="num">${p.Margem != null ? num(p.Margem) + '%' : '—'}</td>
      <td>${p.Ativo ? '<span class="selo selo-ativo">Ativo</span>' : '<span class="selo selo-inativo">Inativo</span>'}${p.Oferta === 'S' ? '<span class="selo selo-oferta">Oferta</span>' : ''}</td>
    </tr>`).join('');

  if (estado.produtos.length === 0) mostrarVazio('Nenhum produto em cache para esta unidade. Clique em "Sincronizar" para buscar os dados do ERP.');
  else if (total === 0) mostrarVazio('Nenhum produto encontrado com os filtros informados.');
  else mostrarVazio('');

  $('contagem').textContent = total
    ? `Exibindo ${fmtInt.format(inicio + 1)}–${fmtInt.format(inicio + itens.length)} de ${fmtInt.format(total)}`
    : '';
  $('pagInfo').textContent = `Página ${estado.pagina} de ${paginas}`;
  $('pagAnterior').disabled = estado.pagina <= 1;
  $('pagProxima').disabled = estado.pagina >= paginas;
}

// ---------- sincronização ----------
async function sincronizar() {
  aviso('');
  try {
    const { status, dados } = await api(`/api/sincronizar?cnpj=${estado.cnpj}`, { method: 'POST' });
    if (status === 409) aviso('Já existe uma sincronização em andamento; acompanhando o progresso.', 'ok');
    acompanharSincronizacao();
  } catch (e) {
    aviso(e.message, 'erro');
  }
}

function modoSincronizando(ativo) {
  const btn = $('btnSincronizar');
  btn.disabled = ativo;
  btn.classList.toggle('girando', ativo);
  btn.querySelector('span').textContent = ativo ? 'Sincronizando…' : 'Sincronizar';
  $('unidade').disabled = ativo;
  $('progresso').hidden = !ativo;
}

function acompanharSincronizacao() {
  clearTimeout(estado.timerStatus);
  modoSincronizando(true);
  const consultar = async () => {
    try {
      const { dados: s } = await api('/api/sincronizar/status');
      const barra = $('progBarra');
      $('progFase').textContent = s.fase || 'Iniciando…';
      if (s.total > 0) {
        const pct = Math.round((s.processados / s.total) * 100);
        barra.classList.remove('indeterminada');
        barra.style.width = `${pct}%`;
        $('progTexto').textContent = `${fmtInt.format(s.processados)} de ${fmtInt.format(s.total)} (${pct}%)` + (s.falhas ? ` · ${fmtInt.format(s.falhas)} falhas` : '');
      } else {
        barra.classList.add('indeterminada');
        barra.style.width = '';
        $('progTexto').textContent = s.encontrados ? `${fmtInt.format(s.encontrados)} produtos encontrados` : '';
      }
      if (s.executando) {
        estado.timerStatus = setTimeout(consultar, 1000);
        return;
      }
      modoSincronizando(false);
      aviso(s.mensagem, s.sucesso ? 'ok' : 'erro');
      if (s.cnpj && s.cnpj !== estado.cnpj) $('unidade').value = s.cnpj;
      await trocarUnidade();
    } catch (e) {
      estado.timerStatus = setTimeout(consultar, 3000);
    }
  };
  consultar();
}

// ---------- detalhe (consulta ao vivo no ERP) ----------
const SECOES = [
  ['Identificação', [
    ['Código', 'Codigo'], ['SKU', 'SKU'], ['Código de barras', 'CodigoBarras'],
    ['Descrição PDV', 'DescricaoPDV'], ['Marca', 'Marca'], ['NCM', 'CodigoNCM'],
    ['Departamento', 'Departamento'], ['Grupo', 'Grupo'], ['Unidade', unidadeVenda], ['Balança', (p) => ({ P: 'P - Pesável', U: 'U - Unitário', N: 'N - Não usa balança' }[p.Balanca] || '—')],
    ['Embalagem', (p) => `${p.TipoEmbalagem || ''} ${p.QuantidadeEmbalagem ?? ''}`.trim()],
    ['Status', 'Status'], ['Bloqueado', (p) => (p.Bloqueado === 'S' ? 'Sim' : 'Não')],
  ]],
  ['Preços', [
    ['Preço', 'Preco', moeda], ['Preço PDV', 'PrecoPDV', moeda], ['Preço etiqueta', 'PrecoEtiqueta', moeda],
    ['Preço normal', 'PrecoNormal', moeda], ['Preço anterior', 'PrVendaAnt', moeda], ['Alteração do preço', 'DtPrVenda'],
    ['Oferta', (p) => (p.Oferta === 'S' ? 'Sim' : 'Não')], ['Data oferta', 'DataOferta'], ['Margem', (p) => (p.Margem != null ? num(p.Margem) + '%' : '—')],
  ]],
  ['Estoque', [
    ['Estoque', 'Estoque', num], ['Estoque 1', 'Estoque1', num], ['Estoque 2', 'Estoque2', num],
    ['Estoque 3', 'Estoque3', num], ['Estoque mínimo', 'EstoqueMinimo', num], ['Estoque máximo', 'EstoqueMaximo', num],
    ['Venda média diária', 'VendaMediaDiaria', num], ['Setor loja', 'SetorLoja'], ['Setor depósito', 'SetorDeposito'],
  ]],
  ['Custos e compras', [
    ['Custo médio', 'CustoMedio', moeda], ['Custo compra', 'CustoCompra', moeda], ['Custo empresa', 'CustoEmpresa', moeda],
    ['Custo fiscal', 'CustoFiscal', moeda], ['Preço últ. compra', 'PrUltComp', moeda], ['Qtd. últ. compra', 'QultComp', num],
    ['Data últ. compra', 'DtUltComp'], ['Últ. fornecedor', 'UltForn'], ['% impostos', (p) => (p.PercImpostos != null ? num(p.PercImpostos) + '%' : '—')],
  ]],
];

function valorCampo(p, chave, fmt) {
  const v = typeof chave === 'function' ? chave(p) : p[chave];
  if (fmt) return fmt(v);
  return v === '' || v == null ? '—' : v;
}

function abrirDetalhe(codigo) {
  const resumo = estado.produtos.find((p) => String(p.Codigo) === String(codigo));
  $('detCodigo').textContent = `Código ${codigo}`;
  $('detTitulo').textContent = resumo ? `${resumo.Descricao} ${resumo.Complemento || ''}`.trim() : '';
  $('fundoDetalhe').hidden = false;
  $('detalhe').classList.add('aberto');
  $('detalhe').setAttribute('aria-hidden', 'false');
  carregarDetalhe(codigo);
}

async function carregarDetalhe(codigo) {
  const corpo = $('detCorpo');
  corpo.innerHTML = '<div class="carregando">Consultando o ERP…</div>';
  try {
    const { dados } = await api(`/api/produto/${codigo}?cnpj=${estado.cnpj}`);
    const p = dados.produto;
    $('detTitulo').textContent = `${p.Descricao} ${p.Complemento || ''}`.trim();
    const secoes = SECOES.map(([titulo, campos]) => `
      <div class="det-secao">
        <h3>${titulo}</h3>
        <div class="det-grade">
          ${campos.map(([rotulo, chave, fmt]) => `<div class="det-item"><span>${rotulo}</span><strong>${esc(valorCampo(p, chave, fmt))}</strong></div>`).join('')}
        </div>
      </div>`).join('');
    const todos = Object.entries(p)
      .map(([k, v]) => `<tr><td>${esc(k)}</td><td>${esc(typeof v === 'object' ? JSON.stringify(v) : v)}</td></tr>`)
      .join('');
    corpo.innerHTML = `
      <div class="det-acoes">
        <span class="mudo" style="margin-right:auto;align-self:center">Atualizado no ERP em ${esc(p.DataHoraManutencao || '—')}</span>
        <button class="btn btn-secundario btn-peq" id="detRecarregar">Recarregar do ERP</button>
      </div>
      ${secoes}
      <details class="det-todos"><summary>Todos os campos retornados pela API (${Object.keys(p).length})</summary><table>${todos}</table></details>`;
    $('detRecarregar').onclick = () => carregarDetalhe(codigo);
  } catch (e) {
    corpo.innerHTML = `<div class="aviso erro">${esc(e.message)}</div>`;
  }
}

function fecharDetalhe() {
  $('detalhe').classList.remove('aberto');
  $('detalhe').setAttribute('aria-hidden', 'true');
  $('fundoDetalhe').hidden = true;
}

// ---------- exportação ----------
function exportarCsv() {
  const colunas = [
    ['Código', 'Codigo'], ['Código de barras', 'CodigoBarras'], ['Descrição', 'Descricao'], ['Complemento', 'Complemento'],
    ['Marca', 'Marca'], ['Departamento', '_depto'], ['Unidade', '_un'], ['Preço', 'Preco'], ['Estoque', 'Estoque'],
    ['Custo médio', 'CustoMedio'], ['Margem', 'Margem'], ['Ativo', 'Ativo'], ['Oferta', 'Oferta'], ['NCM', 'CodigoNCM'],
  ];
  const cel = (v) => {
    if (typeof v === 'number') return String(v).replace('.', ',');
    if (typeof v === 'boolean') return v ? 'Sim' : 'Não';
    const s = String(v ?? '');
    return /[;"\n]/.test(s) ? `"${s.replace(/"/g, '""')}"` : s;
  };
  const linhas = [colunas.map((c) => c[0]).join(';')]
    .concat(estado.filtrados.map((p) => colunas.map(([, k]) => cel(p[k])).join(';')));
  const blob = new Blob(['﻿' + linhas.join('\r\n')], { type: 'text/csv;charset=utf-8' });
  const a = document.createElement('a');
  a.href = URL.createObjectURL(blob);
  a.download = `produtos_${estado.cnpj}.csv`;
  a.click();
  URL.revokeObjectURL(a.href);
}

// ---------- eventos ----------
let timerBusca;
$('busca').addEventListener('input', () => { clearTimeout(timerBusca); timerBusca = setTimeout(aplicarFiltros, 150); });
['fDepto', 'fSituacao', 'fEstoque'].forEach((id) => $(id).addEventListener('change', aplicarFiltros));
$('unidade').addEventListener('change', () => { aviso(''); trocarUnidade(); });
$('btnSincronizar').addEventListener('click', sincronizar);
$('btnExportar').addEventListener('click', exportarCsv);
$('pagAnterior').addEventListener('click', () => { estado.pagina--; renderizar(); });
$('pagProxima').addEventListener('click', () => { estado.pagina++; renderizar(); });
document.querySelectorAll('.tabela th').forEach((th) => th.addEventListener('click', () => {
  const campo = th.dataset.campo;
  estado.ordem = { campo, dir: estado.ordem.campo === campo ? -estado.ordem.dir : 1 };
  ordenar();
  renderizar();
}));
$('linhas').addEventListener('click', (e) => {
  const tr = e.target.closest('tr[data-codigo]');
  if (tr) abrirDetalhe(tr.dataset.codigo);
});
$('detFechar').addEventListener('click', fecharDetalhe);
$('fundoDetalhe').addEventListener('click', fecharDetalhe);
document.addEventListener('keydown', (e) => { if (e.key === 'Escape') fecharDetalhe(); });

// Retoma o acompanhamento se uma sincronização já estiver rodando (ex.: página recarregada).
(async () => {
  await carregarUnidades();
  try {
    const { dados } = await api('/api/sincronizar/status');
    if (dados.executando) acompanharSincronizacao();
  } catch { /* servidor indisponível */ }
})();
