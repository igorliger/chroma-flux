#!/usr/bin/env bash
# =============================================================================
# Chroma Flux — health check barato para a API (PostgREST) do Supabase
#
#   sudo bash health-rest.sh            # só mostra o que vai mudar (nada muda)
#   sudo bash health-rest.sh medir      # CPU do Supabase por 3 minutos (cgroup)
#   sudo bash health-rest.sh aplicar    # aplica (reinicia só rest e api-gw; volta sozinho se falhar)
#   sudo bash health-rest.sh zerar      # pg_stat_statements_reset()
#   sudo bash health-rest.sh relatorio  # top do pg_stat_statements + erros no log do rest
#   sudo bash health-rest.sh desfazer   # volta os arquivos do backup deste script
#
# Problema (dez/2026): o Envoy checava o PostgREST com GET / a cada 5 s. Esse
# endpoint devolve a especificação OpenAPI e refaz a introspecção inteira do
# schema (~700 ms de CPU cada, às vezes estourando o statement_timeout → 500).
#
# Mudança:
#   - Envoy (volumes/api/envoy/cds.yaml, cluster "rest"): health check em
#     /ready do admin server (porta 3001, só na rede interna do Docker),
#     a cada 15 s.
#   - rest (docker-compose.yml): admin server escuta na rede interna
#     (0.0.0.0 dentro do container; a porta NÃO é publicada), OpenAPI
#     desligada (o site não usa) e health check do Docker a cada 15 s.
# O statement_timeout não é mexido. Só o projeto Supabase do Chroma Flux.
# =============================================================================
set -euo pipefail

DIR="/opt/chroma-flux/supabase"
COMPOSE="$DIR/docker-compose.yml"
CDS="$DIR/volumes/api/envoy/cds.yaml"
OVR="$DIR/docker-compose.override.yml"
HOJE="$(date +%Y%m%d)"
MODO="${1:-verificar}"

[[ $EUID -eq 0 ]] || { echo "Rode com sudo."; exit 1; }
cd "$DIR"

dc() { if [[ -f "$OVR" ]]; then docker compose -f "$COMPOSE" -f "$OVR" "$@"; else docker compose -f "$COMPOSE" "$@"; fi; }
oculta() { sed -E 's/eyJ[A-Za-z0-9._-]{10,}/<JWT-oculto>/g; s/((KEY|SECRET|PASSWORD|PASS|TOKEN|DSN)[A-Za-z_"]*[[:space:]]*[=:][[:space:]]*).+/\1<oculto>/I'; }
psql_db() { docker exec -i supabase-db psql -U postgres -d postgres -v ON_ERROR_STOP=1 -X -q "$@"; }

# -----------------------------------------------------------------------------
# CPU pelo cgroup
# -----------------------------------------------------------------------------
cpu_usec() {
  local id f
  id="$(docker inspect -f '{{.Id}}' "$1" 2>/dev/null)" || { echo 0; return; }
  for f in "/sys/fs/cgroup/system.slice/docker-$id.scope/cpu.stat" "/sys/fs/cgroup/docker/$id/cpu.stat"; do
    [[ -r $f ]] && { awk '/^usage_usec/ {print $2}' "$f"; return; }
  done
  echo 0
}

medir() {
  local seg="${1:-180}" c
  local -a nomes; mapfile -t nomes < <(docker ps --format '{{.Names}}' | grep '^supabase-' | sort)
  declare -A a
  for c in "${nomes[@]}"; do a[$c]=$(cpu_usec "$c"); done
  echo "==> Medindo CPU do Supabase por $seg s (não feche o terminal)..."
  sleep "$seg"
  local total=0 d
  printf '%-26s %s\n' "container" "% de 1 núcleo"
  for c in "${nomes[@]}"; do
    d=$(( $(cpu_usec "$c") - ${a[$c]} ))
    total=$(( total + d ))
    awk -v d="$d" -v s="$seg" -v n="$c" 'BEGIN{printf "%-26s %6.2f%%\n", n, d/(s*1e6)*100}'
  done
  awk -v d="$total" -v s="$seg" 'BEGIN{p=d/(s*1e6)*100; printf "%-26s %6.2f%%  (= %.2f%% da VPS de 2 núcleos)\n", "TOTAL Supabase", p, p/2}'
}

# -----------------------------------------------------------------------------
# Relatório: pg_stat_statements + erros no log do rest
# -----------------------------------------------------------------------------
relatorio() {
  echo "==> pg_stat_statements (top 8 por tempo total)"
  psql_db -P pager=off <<'SQL'
set search_path = public, extensions;
select to_char(stats_reset at time zone 'America/Sao_Paulo', 'DD/MM HH24:MI') as zerado_em from pg_stat_statements_info;
select calls as chamadas,
       round((total_exec_time / 1000)::numeric, 1) as total_s,
       round(mean_exec_time::numeric, 1) as media_ms,
       left(regexp_replace(query, '\s+', ' ', 'g'), 60) as consulta
from pg_stat_statements
order by total_exec_time desc
limit 8;
select coalesce(sum(calls) filter (where query like '%base_types%recurse%'), 0) as introspeccao_chamadas,
       coalesce(round((sum(total_exec_time) filter (where query like '%base_types%recurse%') / 1000)::numeric, 1), 0) as introspeccao_s
from pg_stat_statements;
SQL
  local desde
  desde="$(docker inspect -f '{{.State.StartedAt}}' supabase-rest)"
  echo "==> Log do supabase-rest desde que ele subiu ($desde)"
  echo "    statement timeout: $(docker logs --since "$desde" supabase-rest 2>&1 | grep -ci 'statement timeout' || true)"
  echo "    respostas 500:     $(docker logs --since "$desde" supabase-rest 2>&1 | grep -cE '" 500 ' || true)"
  echo "    respostas 503:     $(docker logs --since "$desde" supabase-rest 2>&1 | grep -cE '" 503 ' || true)"
  echo "==> Health check do Docker no rest: $(docker inspect -f '{{.State.Health.Status}}' supabase-rest)"
}

# -----------------------------------------------------------------------------
# Testes de saúde
# -----------------------------------------------------------------------------
pronto_interno() {
  # O Envoy (outro container) alcança o /ready do admin server pela rede interna?
  docker exec supabase-envoy bash -c 'exec 3<>/dev/tcp/rest/3001 && printf "GET /ready HTTP/1.0\r\nHost: rest\r\n\r\n" >&3 && head -1 <&3' 2>/dev/null | tr -d '\r'
}

saude() {
  local k ok c st
  k="$(grep -E '^ANON_KEY=' "$DIR/.env" | head -1 | cut -d= -f2- | tr -d '"'"'"' ')"
  for _ in $(seq 1 30); do
    ok=1
    st="$(docker inspect -f '{{.State.Health.Status}}' supabase-rest 2>/dev/null || echo x)"; [[ $st == healthy ]] || ok=0
    [[ "$(pronto_interno)" == *" 200"* ]] || ok=0
    c=$(curl -s -o /dev/null -w '%{http_code}' -H "apikey: $k" "http://127.0.0.1:8000/rest/v1/holidays?select=id&limit=1"); [[ $c == 200 ]] || ok=0
    c=$(curl -s -o /dev/null -w '%{http_code}' -H "apikey: $k" http://127.0.0.1:8000/auth/v1/health); [[ $c == 200 ]] || ok=0
    c=$(curl -s -o /dev/null -w '%{http_code}' -H "apikey: $k" http://127.0.0.1:8000/storage/v1/status); [[ $c == 200 ]] || ok=0
    (( ok )) && return 0
    sleep 4
  done
  echo "   (rest: $st · /ready interno: $(pronto_interno) · /rest/v1: $c)"
  return 1
}

# -----------------------------------------------------------------------------
# Gera as versões novas dos dois arquivos (sem gravar)
# -----------------------------------------------------------------------------
gerar() {
  python3 - "$COMPOSE" "$CDS" "$1" "$2" <<'PY'
import re, sys
compose, cds, out_compose, out_cds = sys.argv[1:5]

def fail(msg):
    sys.exit("!! " + msg + " Nada foi feito.")

# ---------- cds.yaml: cluster "rest" ----------
L = open(cds).read().split("\n")
ini = [i for i, l in enumerate(L) if re.match(r"""^\s*- ['"]?@type['"]?:\s*type\.googleapis\.com/envoy\.config\.cluster\.v3\.Cluster\s*$""", l)]
bloco = None
for n, i in enumerate(ini):
    fim = ini[n + 1] if n + 1 < len(ini) else len(L)
    ind = len(L[i]) - len(L[i].lstrip())
    if any(re.match(r"^\s*name:\s*['\"]?rest['\"]?\s*$", L[j]) and len(L[j]) - len(L[j].lstrip()) == ind + 2 for j in range(i, fim)):
        # o bloco acaba antes da próxima chave de mesmo nível que o "- '@type'"
        for j in range(i + 1, fim):
            if L[j].strip() and len(L[j]) - len(L[j].lstrip()) <= ind:
                fim = j; break
        bloco = (i, fim); break
if not bloco:
    fail("Não achei o cluster 'rest' no cds.yaml.")
a, b = bloco
R = L[a:b]
txt = "\n".join(R)

if "health_check_config" not in txt:
    pv = [j for j, l in enumerate(R) if re.match(r"^\s*port_value:\s*3000\s*$", l)]
    ep = [j for j, l in enumerate(R) if re.match(r"^\s*(- )?endpoint:\s*$", l)]
    if len(pv) != 1 or not ep:
        fail("O endpoint do rest no cds.yaml não está no formato esperado (port_value: 3000).")
    e = ep[0]
    filho = R[e + 1]
    ind = " " * (len(filho) - len(filho.lstrip()))
    if not filho.lstrip().startswith("address:"):
        fail("O endpoint do rest no cds.yaml não está no formato esperado (address:).")
    R[pv[0] + 1:pv[0] + 1] = [ind + "health_check_config:", ind + "  port_value: 3001"]

hc = [j for j, l in enumerate(R) if re.match(r"^\s*health_checks:\s*$", l)]
if len(hc) != 1:
    fail("Não achei 'health_checks:' no cluster rest do cds.yaml.")
h = hc[0]; hind = len(R[h]) - len(R[h].lstrip())
achou_int = achou_path = False
for j in range(h + 1, len(R)):
    l = R[j]
    if l.strip() and len(l) - len(l.lstrip()) <= hind:
        break
    m = re.match(r"^(\s*(- )?)interval:\s*\S+\s*$", l)
    if m:
        R[j] = m.group(1) + "interval: 15s"; achou_int = True
    m = re.match(r"^(\s*)path:\s*\S*\s*$", l)
    if m:
        R[j] = m.group(1) + "path: /ready"; achou_path = True
if not (achou_int and achou_path):
    fail("O health check do rest no cds.yaml não tem interval/path no formato esperado.")
L[a:b] = R
open(out_cds, "w").write("\n".join(L))

# ---------- docker-compose.yml: serviço "rest" ----------
C = open(compose).read().split("\n")
try:
    s = next(i for i, l in enumerate(C) if re.match(r"^  rest:\s*$", l))
except StopIteration:
    fail("Não achei o serviço 'rest' no docker-compose.yml.")
e = next((i for i in range(s + 1, len(C)) if re.match(r"^  \S", C[i]) or re.match(r"^\S", C[i])), len(C))
S = C[s:e]

def acha(nome):
    return [j for j, l in enumerate(S) if re.match(r"^\s*(- )?['\"]?" + nome + r"['\"]?\s*[:=]", l)]

host = acha("PGRST_ADMIN_SERVER_HOST")
porta = acha("PGRST_ADMIN_SERVER_PORT")
if len(host) != 1 or len(porta) != 1:
    fail("Não achei PGRST_ADMIN_SERVER_HOST/PORT no serviço rest do docker-compose.yml.")
j = host[0]
m = re.match(r"^(\s*)(- )?(['\"]?)PGRST_ADMIN_SERVER_HOST(['\"]?)(\s*)([:=])", S[j])
pre, lista, sep = m.group(1) + (m.group(2) or ""), bool(m.group(2)), m.group(6)
def linha(nome, valor):
    return f'{pre}{nome}={valor}' if sep == "=" else f'{pre}{nome}: "{valor}"'
S[j] = linha("PGRST_ADMIN_SERVER_HOST", "0.0.0.0")

om = acha("PGRST_OPENAPI_MODE")
if om:
    S[om[0]] = linha("PGRST_OPENAPI_MODE", "disabled")
else:
    S.insert(j + 1, linha("PGRST_OPENAPI_MODE", "disabled"))

hk = [k for k, l in enumerate(S) if re.match(r"^\s*healthcheck:\s*$", l)]
if len(hk) == 1:
    kind = len(S[hk[0]]) - len(S[hk[0]].lstrip())
    for k in range(hk[0] + 1, len(S)):
        if S[k].strip() and len(S[k]) - len(S[k].lstrip()) <= kind:
            break
        m = re.match(r"^(\s*)interval:\s*\S+\s*$", S[k])
        if m:
            S[k] = m.group(1) + "interval: 15s"
C[s:e] = S
open(out_compose, "w").write("\n".join(C))
PY
}

conferir_compose() {
  # O compose aceita o arquivo novo e o resultado é o esperado?
  local novo="$1"
  local -a fs=(-f "$novo"); [[ -f "$OVR" ]] && fs+=(-f "$OVR")
  docker compose "${fs[@]}" config --format json | python3 -c '
import json, sys
r = json.load(sys.stdin)["services"]["rest"]
env = r.get("environment") or {}
assert env.get("PGRST_ADMIN_SERVER_HOST") == "0.0.0.0", "admin host"
assert env.get("PGRST_ADMIN_SERVER_PORT") in ("3001", 3001), "admin port"
assert env.get("PGRST_OPENAPI_MODE") == "disabled", "openapi"
pub = [p for p in (r.get("ports") or [])]
assert not pub, "rest não pode ter porta publicada"
print("   compose ok: admin 0.0.0.0:3001 (sem porta publicada), OpenAPI desligada, healthcheck", (r.get("healthcheck") or {}).get("interval"))
'
}

voltar() {
  local bc="$1" bd="$2"
  echo "==> Voltando para a configuração anterior..."
  cp -p "$bc" "$COMPOSE"
  cat "$bd" > "$CDS"          # escreve no mesmo arquivo: o bind mount do Envoy enxerga
  dc up -d rest
  dc restart api-gw
}

backup_nome() { local f="$1.bak-$HOJE"; [[ -e $f ]] && f="$1.bak-$HOJE-$(date +%H%M%S)"; echo "$f"; }

case "$MODO" in
  medir)     medir "${2:-180}"; exit 0 ;;
  zerar)     psql_db -c "set search_path = public, extensions; select pg_stat_statements_reset();" >/dev/null
             echo "==> pg_stat_statements zerado às $(date +%H:%M). Espere 10 minutos e rode: sudo bash $0 relatorio"; exit 0 ;;
  relatorio) relatorio; exit 0 ;;
  desfazer)
    bc="$(ls -1t "$COMPOSE".bak-* 2>/dev/null | head -1)"; bd="$(ls -1t "$CDS".bak-* 2>/dev/null | head -1)"
    [[ -n $bc && -n $bd ]] || { echo "!! Não achei os backups."; exit 1; }
    echo "==> Usando $bc e $bd"; voltar "$bc" "$bd"; echo "==> Desfeito."; exit 0 ;;
esac

[[ -f $COMPOSE && -f $CDS ]] || { echo "!! Não achei $COMPOSE ou $CDS. Nada foi feito."; exit 1; }

nc="$DIR/.docker-compose.novo.yml"; nd="$(mktemp)"
trap 'rm -f "$nc" "$nd"' EXIT
gerar "$nc" "$nd"
python3 -c 'import sys, yaml; [yaml.safe_load(open(f)) for f in sys.argv[1:]]' "$nc" "$nd" || { echo "!! Os arquivos novos não são YAML válido. Nada foi feito."; exit 1; }

echo "==> O que muda no $CDS:"
diff -u "$CDS" "$nd" | oculta || true
echo "------------------------------------------------------------------"
echo "==> O que muda no $COMPOSE:"
diff -u "$COMPOSE" "$nc" | oculta || true
echo "------------------------------------------------------------------"
conferir_compose "$nc"

if [[ "$MODO" != "aplicar" ]]; then
  echo "Nada foi mudado. Para aplicar (a API fica fora do ar alguns segundos): sudo bash $0 aplicar"
  exit 0
fi

bc="$(backup_nome "$COMPOSE")"; bd="$(backup_nome "$CDS")"
cp -p "$COMPOSE" "$bc"; cp -p "$CDS" "$bd"
echo "==> Backups: $bc e $bd"

cp "$nc" "$COMPOSE"
cat "$nd" > "$CDS"            # mesmo arquivo (inode): o bind mount do Envoy enxerga

echo "==> Recriando só o rest e reiniciando só o api-gw (Envoy)..."
dc up -d rest
dc restart api-gw

echo "==> Testando (até 2 minutos)..."
if saude; then
  echo "==> Tudo respondendo:"
  echo "    /ready interno (Envoy → rest:3001): $(pronto_interno)"
  echo "    Health check do Docker no rest: $(docker inspect -f '{{.State.Health.Status}}' supabase-rest)"
  echo "    https://api.chromaflux.com.br/auth/v1/health: $(curl -s -o /dev/null -w '%{http_code}' https://api.chromaflux.com.br/auth/v1/health) (401 sem chave é normal)"
  echo "    https://chromaflux.com.br: $(curl -s -o /dev/null -w '%{http_code}' -L https://chromaflux.com.br)"
  echo "Pronto. Agora: sudo bash $0 zerar  → espere 10 min →  sudo bash $0 relatorio  e  sudo bash $0 medir"
else
  echo "!! Algo não respondeu depois da mudança."
  voltar "$bc" "$bd"
  if saude; then echo "==> Voltou para a configuração anterior e está respondendo. Nada mudou."; else echo "!! Mesmo depois de voltar, algo não respondeu — me mande este print."; fi
  exit 1
fi
