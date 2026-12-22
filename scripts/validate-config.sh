#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

echo "Checking shell script syntax..."
for script in scripts/*.sh docker/postgres-entrypoint.sh deploy/certbot/reload-nginx.sh; do
  bash -n "$script"
done

if command -v shellcheck >/dev/null 2>&1; then
  shellcheck scripts/*.sh docker/postgres-entrypoint.sh deploy/certbot/reload-nginx.sh
fi

echo "Checking static Nginx, Compose, deploy, and env-template invariants..."
python3 - <<'PY'
import pathlib, re, sys

root = pathlib.Path(".")
errors = []

def read(rel):
    return (root / rel).read_text(encoding="utf-8")

def parse_env(rel):
    env = {}
    for line in read(rel).splitlines():
        line = line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        k, v = line.split("=", 1)
        env[k.strip()] = v.strip()
    return env

def parse_mem_mb(val):
    m = re.fullmatch(r"(\d+)([mg])", val.lower())
    if not m:
        raise ValueError(f"Unsupported memory limit format: {val}")
    n, unit = int(m.group(1)), m.group(2)
    return n * 1024 if unit == "g" else n

# 1. Cloudflare realip & geo peer CIDRs must stay identical
cf_conf = read("deploy/nginx/snippets/bemol-cloudflare.conf")
real_ips = set(re.findall(r"^\s*set_real_ip_from\s+([^;\s]+);", cf_conf, re.M))
geo_block = re.search(r"geo\s+\$realip_remote_addr\s+\$bemol_cloudflare_peer\s*\{([^}]*)\}", cf_conf, re.S)
if not geo_block:
    errors.append("bemol-cloudflare.conf: missing geo $realip_remote_addr $bemol_cloudflare_peer block")
else:
    geo_ips = set(re.findall(r"^\s*([0-9a-fA-F.:/]+)\s+1;", geo_block.group(1), re.M))
    if real_ips != geo_ips:
        errors.append(f"bemol-cloudflare.conf: set_real_ip_from ({len(real_ips)}) != geo peer CIDRs ({len(geo_ips)})")

# 2. Nginx application edge boundaries & headers
app_conf = read("deploy/nginx/snippets/bemol-common.conf") + read("deploy/nginx/snippets/bemol-application.conf") + read("deploy/nginx/snippets/bemol-proxy.conf")
for private_loc in [r"location\s+\^~\s+/actuator\s*\{\s*return\s+403;",
                    r"location\s+=\s+/api/v1\s*\{\s*return\s+403;",
                    r"location\s+\^~\s+/api/v1/\s*\{\s*return\s+403;"]:
    if not re.search(private_loc, app_conf, re.S):
        errors.append(f"bemol-application.conf: missing 403 block matching {private_loc}")

if not re.search(r"proxy_intercept_errors\s+off;", app_conf):
    errors.append("bemol-application.conf: proxy_intercept_errors must be off")

rate_loc = re.search(r"location\s+=\s+/__bemol/rate-limited\s*\{([^}]*)\}", app_conf, re.S)
if not rate_loc or "default_type text/plain;" not in rate_loc.group(1) or "charset off;" not in rate_loc.group(1):
    errors.append("bemol-application.conf: /__bemol/rate-limited must keep default_type text/plain and charset off")

if re.search(r"proxy_pass\s+.*:(8080|8180)\b", app_conf):
    errors.append("bemol-application.conf: public edge must never proxy_pass directly to API ports 8080/8180")

for loc_m in re.finditer(r"location\s+[^{]+\{([^}]*)\}", app_conf, re.S):
    if re.search(r"\badd_header\b", loc_m.group(1)):
        errors.append("bemol-application.conf: add_header inside location overrides server-level security headers")

# 3. Nginx conf.d IPv6 /64 limit key, per-env isolation, and upstream port sync
main_conf = read("deploy/nginx/conf.d/bemol.conf")
if not re.search(r"map\s+\$binary_remote_addr\s+\$bemol_network_key\s*\{[^}]*\.\{8\}\)\.\{8\}", main_conf, re.S):
    errors.append("conf.d/bemol.conf: $bemol_network_key must group IPv6 addresses by /64 prefix")
if not re.search(r'map\s+\$host\s+\$bemol_client_limit_key\s*\{[^}]*default\s+"\$bemol_env:\$bemol_network_key";', main_conf, re.S):
    errors.append("conf.d/bemol.conf: institutional $bemol_client_limit_key default must use $bemol_env:$bemol_network_key")

staging_env = parse_env(".env.staging.example")
prod_env = parse_env(".env.production.example")

for env_name, env_map in [("staging", staging_env), ("production", prod_env)]:
    up = re.search(rf"upstream\s+bemol_ui_{env_name}\s*\{{([^}}]*)\}}", main_conf, re.S)
    expected_port = env_map.get("UI_HOST_PORT")
    if not up or f"127.0.0.1:{expected_port};" not in up.group(1):
        errors.append(f"conf.d/bemol.conf: upstream bemol_ui_{env_name} must match .env.{env_name}.example UI_HOST_PORT={expected_port}")

# 4. Env template port isolation, memory budgets (3.7 GiB VPS ceiling), no prod auto-login, required compose vars
for port_key in ("UI_HOST_PORT", "API_HOST_PORT"):
    if staging_env.get(port_key) == prod_env.get(port_key):
        errors.append(f".env.*.example: staging and production share {port_key}={staging_env.get(port_key)}")

mem_keys = ("UI_MEMORY_LIMIT", "API_MEMORY_LIMIT", "POSTGRES_MEMORY_LIMIT", "REDIS_MEMORY_LIMIT")
total_mem = 0
for key in mem_keys:
    s_mb = parse_mem_mb(staging_env[key])
    p_mb = parse_mem_mb(prod_env[key])
    if s_mb > p_mb:
        errors.append(f".env.*.example: staging {key} ({s_mb}m) exceeds production ({p_mb}m)")
    total_mem += s_mb + p_mb
if total_mem > 3700:
    errors.append(f".env.*.example: combined staging + production memory ({total_mem} MiB) exceeds 3700 MiB VPS budget")

if any(k.startswith("AUTO_LOGIN_") for k in prod_env) or "AUTO_LOGIN_" in read("compose.production.yaml"):
    errors.append("production config must never declare AUTO_LOGIN_* variables")

compose_text = read("compose.yaml")
required_vars = set(re.findall(r"\$\{([A-Z0-9_]+):\?", compose_text)) - {"BEMOL_ENV"}
for env_name, env_map in [("staging", staging_env), ("production", prod_env)]:
    missing = sorted(required_vars - set(env_map))
    if missing:
        errors.append(f".env.{env_name}.example: missing required compose.yaml keys: {missing}")

# 5. Deploy script must never run backups
deploy_sh = read("scripts/deploy.sh")
if re.search(r"\b(backup-postgres|pg_dump)\b", deploy_sh):
    errors.append("scripts/deploy.sh must never invoke backup-postgres or pg_dump")

if errors:
    print("Static config validation failed:", file=sys.stderr)
    for err in errors:
        print(f"  - {err}", file=sys.stderr)
    sys.exit(1)

print(f"OK: validated {len(real_ips)} Cloudflare CIDRs, Nginx edge/rate-limit rules, compose required vars ({len(required_vars)}), and VPS memory budget ({total_mem}/3700 MiB).")
PY
