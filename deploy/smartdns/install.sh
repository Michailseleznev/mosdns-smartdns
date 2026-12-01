#!/usr/bin/env bash
set -Eeuo pipefail

main() {
    name=mihmih-smartdns
    config_dir=/etc/$name
    resolver_unit=$name-resolver.service
    proxy_unit=$name-proxy.service
    firewall_unit=$name-firewall.service
    units=("$firewall_unit" "$resolver_unit" "$proxy_unit")
    mosdns_version=v5.3.4

    bind_ip=
    public_ip=
    tls_domain=
    tls_cert=
    tls_key=
    email=
    domains_file=
    clients=()

    while (($#)); do
        case "$1" in
            -h|--help)
                usage
                return
                ;;
            --allow|--bind-ip|--public-ip|--tls-domain|--tls-cert|--tls-key|--email|--domains)
                (($# >= 2)) && [[ $2 != --* ]] || die "$1 requires a value."
                case "$1" in
                    --allow) clients+=("$2") ;;
                    --bind-ip) bind_ip=$2 ;;
                    --public-ip) public_ip=$2 ;;
                    --tls-domain) tls_domain=$2 ;;
                    --tls-cert) tls_cert=$2 ;;
                    --tls-key) tls_key=$2 ;;
                    --email) email=$2 ;;
                    --domains) domains_file=$2 ;;
                esac
                shift 2
                ;;
            *) die "Unknown option $1. See --help." ;;
        esac
    done

    (("${#clients[@]}" > 0)) || die "Use --allow to grant access to a client IPv4 address or CIDR."
    ((EUID == 0)) || die "Run the installer as root."
    [[ -d /run/systemd/system ]] || die "This installer requires Linux with systemd."
    command -v apt-get >/dev/null && command -v python3 >/dev/null ||
        die "This installer requires APT and Python 3 on Ubuntu or Debian."

    case "$(uname -m)" in
        x86_64) arch=amd64; archive_sha=3abcc73080789eb1ccca78dab5049b85ac1e9b8f865ab60158a527b77cd72e85 ;;
        aarch64) arch=arm64; archive_sha=82d80a1a21606fca0bc6b65ac6f90d30cff6bb4a19a6ab6a246cf247dbb78bc0 ;;
        *) die "Supported architectures are amd64 and arm64." ;;
    esac

    exec 9>"/run/lock/$name.lock"
    flock -n 9 || die "Another installation is running."
    if [[ -z $bind_ip ]]; then
        bind_ip=$(ip -4 route get 1.1.1.1 | awk '{for (i=1; i<NF; i++) if ($i=="src") print $(i+1)}' | head -n1)
    fi
    [[ -n $bind_ip ]] || die "Unable to detect a listen address. Pass --bind-ip."
    public_ip=${public_ip:-$bind_ip}
    [[ -z $tls_cert && -z $tls_key || -n $tls_cert && -n $tls_key && -n $tls_domain ]] ||
        die "--tls-cert and --tls-key must be given together with --tls-domain."
    if [[ -n $tls_domain && -z $tls_cert && -z $email ]]; then
        die "Pass --email for Let's Encrypt or supply --tls-cert and --tls-key."
    fi
    if [[ -n $email && ( -z $tls_domain || -n $tls_cert ) ]]; then
        die "--email is for Let's Encrypt with --tls-domain."
    fi

    work=$(mktemp -d "/etc/.$name.XXXXXXXX")
    stage=$work/config
    mkdir -m 755 "$stage"
    changed=0
    previous=0
    previous_units=()
    previous_enabled=()
    trap finish EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM

    if [[ -e $config_dir || -L $config_dir ]]; then
        [[ ! -L $config_dir && -f $config_dir/.managed ]] ||
            die "$config_dir already exists and is managed separately."
        previous=1
    fi
    for unit in "${units[@]}"; do
        if ((previous)); then
            systemctl is-active --quiet "$unit" && previous_units+=("$unit")
            systemctl is-enabled --quiet "$unit" && previous_enabled+=("$unit")
        else
            [[ $(systemctl show --property=LoadState --value "$unit") == not-found ]] ||
                die "$unit already exists."
        fi
    done

    if [[ -n $domains_file ]]; then
        cp -- "$domains_file" "$stage/routed-domains"
    else
        default_domains > "$stage/routed-domains"
    fi
    render_configs

    if ! ip -o -4 addr show | awk '{split($4, a, "/"); print a[1]}' | grep -Fxq "$bind_ip"; then
        die "$bind_ip is not assigned to this machine. Use --bind-ip for a NAT setup."
    fi
    if ((!previous)); then
        check_port 53 "$bind_ip"
        check_port 443 "$bind_ip"
        check_port 18054 127.0.0.1
        if [[ -n $tls_domain ]]; then
            check_port 853 "$bind_ip"
            check_port 18053 127.0.0.1
            check_port 18443 127.0.0.1
        fi
    fi

    packages=(ca-certificates curl unzip haproxy nftables dnsutils openssl)
    if [[ -n $tls_domain && -z $tls_cert ]]; then
        packages+=(certbot)
    fi
    install_packages "${packages[@]}"

    curl --fail --silent --show-error --location --retry 3 --connect-timeout 10 --max-time 90 \
        "https://github.com/IrineSistiana/mosdns/releases/download/$mosdns_version/mosdns-linux-$arch.zip" \
        -o "$work/mosdns.zip"
    printf '%s  %s\n' "$archive_sha" "$work/mosdns.zip" | sha256sum --check --status
    unzip -p "$work/mosdns.zip" mosdns > "$stage/mosdns"
    chmod 755 "$stage/mosdns"

    if [[ -n $tls_domain ]]; then
        prepare_certificate
    fi

    sed "s|$config_dir/|$stage/|g" "$stage/haproxy.cfg" > "$work/haproxy-check.cfg"
    haproxy -c -f "$work/haproxy-check.cfg"
    nft -c -f "$stage/firewall.nft"
    write_units
    touch "$stage/.managed"

    if ((previous)); then
        for unit in "${units[@]}"; do
            if [[ -f /etc/systemd/system/$unit ]]; then
                cp -a -- "/etc/systemd/system/$unit" "$work/"
            fi
        done
    fi

    changed=1
    if ((previous)); then
        systemctl stop "$proxy_unit" "$resolver_unit"
        mv -- "$config_dir" "$work/previous"
    fi
    mv -- "$stage" "$config_dir"
    for unit in "${units[@]}"; do
        install -m 644 "$work/units/$unit" "/etc/systemd/system/$unit"
    done

    systemctl daemon-reload
    systemctl restart "$firewall_unit"
    systemctl start "$resolver_unit" "$proxy_unit"
    check_deployment
    systemctl enable "${units[@]}"

    if [[ -n $tls_domain && -n $email ]]; then
        mkdir -p /etc/letsencrypt/renewal-hooks/deploy
        install -m 755 "$work/cert-hook" "/etc/letsencrypt/renewal-hooks/deploy/$name"
    fi
    changed=0

    printf '\nSmart DNS ready at %s (UDP/TCP 53, TLS passthrough 443).\n' "$public_ip"
    if [[ -n $tls_domain ]]; then
        printf 'DoH https://%s/dns-query\nDoT %s:853\n' "$tls_domain" "$tls_domain"
    fi
}

usage() {
    cat <<'HELP'
Usage: install.sh --allow CLIENT_IP_OR_CIDR [options]

  --allow CIDR       Allow one IPv4 address or subnet. Repeat for more clients.
  --bind-ip IP       IPv4 address assigned to this host (default: route source).
  --public-ip IP     IPv4 returned for routed names (default: listen address).
  --domains FILE     Replace the default routed domain list, one suffix per line.
  --tls-domain NAME  Enable DNS-over-HTTPS on 443 and DNS-over-TLS on 853.
  --email ADDRESS    Issue/renew a Let's Encrypt certificate (requires TCP 80).
  --tls-cert FILE    Use your own PEM full chain in place of Let's Encrypt.
  --tls-key FILE     Use the corresponding PEM private key.
HELP
}

die() {
    printf 'Smart DNS: %s\n' "$*" >&2
    exit 1
}

check_port() {
    local port=$1 address=$2
    if ss -H -lntu "sport = :$port" |
        awk -v addr="$address:$port" -v p="$port" '$5==addr || $5=="0.0.0.0:"p || $5=="*:"p || $5=="[::]:"p { print }' |
        grep -q .; then
        die "Port $address:$port is already in use."
    fi
}

install_packages() {
    local package
    local missing=()
    for package in "$@"; do
        if [[ $(dpkg-query -W -f='${Status}' "$package" 2>/dev/null) != 'install ok installed' ]]; then
            missing+=("$package")
        fi
    done
    if (("${#missing[@]}")); then
        apt-get update -qq
        DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "${missing[@]}"
    fi
}

prepare_certificate() {
    if [[ -z $tls_cert ]]; then
        lineage=/etc/letsencrypt/live/$name
        tls_cert=$lineage/fullchain.pem
        tls_key=$lineage/privkey.pem
        if [[ ! -r $tls_cert ]] || ! openssl x509 -in "$tls_cert" -noout -checkend 0 >/dev/null ||
            ! openssl x509 -in "$tls_cert" -noout -checkhost "$tls_domain" | grep -q ' does match '; then
            check_port 80 "$bind_ip"
            certbot certonly --standalone --http-01-address "$bind_ip" --non-interactive \
                --agree-tos --email "$email" --cert-name "$name" -d "$tls_domain" --keep-until-expiring
        fi
        cat > "$work/cert-hook" <<'HOOK'
#!/usr/bin/env bash
set -euo pipefail
config=/etc/mihmih-smartdns
[[ ${RENEWED_LINEAGE:-} == /etc/letsencrypt/live/mihmih-smartdns ]] || exit 0
[[ -f $config/acme-domain ]] || exit 0
domain=$(cat "$config/acme-domain")
openssl x509 -in "$RENEWED_LINEAGE/fullchain.pem" -noout -checkhost "$domain" | grep -q ' does match '
umask 077
tmp=$(mktemp "$config/tls.XXXXXXXX")
trap 'rm -f -- "$tmp"' EXIT
cat "$RENEWED_LINEAGE/fullchain.pem" "$RENEWED_LINEAGE/privkey.pem" > "$tmp"
mv -f -- "$tmp" "$config/tls.pem"
systemctl reload mihmih-smartdns-proxy.service
HOOK
        printf '%s\n' "$tls_domain" > "$stage/acme-domain"
    fi

    openssl x509 -in "$tls_cert" -noout -checkend 0 >/dev/null
    openssl x509 -in "$tls_cert" -noout -checkhost "$tls_domain" | grep -q ' does match ' ||
        die "TLS certificate does not match $tls_domain."
    (umask 077; cat -- "$tls_cert" "$tls_key" > "$stage/tls.pem")
}

write_units() {
    mkdir "$work/units"
    cat > "$work/units/$firewall_unit" <<EOF
[Unit]
Description=MihMih Smart DNS client allowlist
Before=$resolver_unit $proxy_unit

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/sbin/nft -f $config_dir/firewall.nft

[Install]
WantedBy=multi-user.target
EOF

    cat > "$work/units/$resolver_unit" <<EOF
[Unit]
Description=MihMih Smart DNS resolver
Requires=$firewall_unit
Wants=network-online.target
After=network-online.target $firewall_unit

[Service]
Type=exec
DynamicUser=yes
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
NoNewPrivileges=yes
PrivateTmp=yes
ExecStart=$config_dir/mosdns start -c $config_dir/mosdns.yaml -d $config_dir
Restart=on-failure
RestartSec=2s

[Install]
WantedBy=multi-user.target
EOF

    cat > "$work/units/$proxy_unit" <<EOF
[Unit]
Description=MihMih Smart DNS TLS passthrough and encrypted DNS
Requires=$firewall_unit $resolver_unit
After=$firewall_unit $resolver_unit

[Service]
Type=notify
ProtectSystem=strict
ProtectHome=yes
RuntimeDirectory=mihmih-smartdns-proxy
PrivateTmp=yes
NoNewPrivileges=yes
ExecStartPre=/usr/sbin/haproxy -c -f $config_dir/haproxy.cfg
ExecStart=/usr/sbin/haproxy -Ws -db -f $config_dir/haproxy.cfg
ExecReload=/usr/sbin/haproxy -c -f $config_dir/haproxy.cfg
ExecReload=/bin/kill -USR2 \$MAINPID
Restart=on-failure
RestartSec=2s

[Install]
WantedBy=multi-user.target
EOF
}

check_deployment() {
    local answer attempt
    for attempt in {1..15}; do
        answer=$(dig "@$bind_ip" "$probe_domain" A +short +time=1 +tries=1 || :)
        if [[ $answer == "$public_ip" ]] &&
            systemctl is-active --quiet "$proxy_unit" &&
            ss -Hltn "src $bind_ip and sport = :443" | grep -q .; then
            return
        fi
        sleep 1
    done
    die "Service startup check failed. See journalctl -u $resolver_unit -u $proxy_unit."
}

finish() {
    local exit_code=$? unit
    if ((exit_code != 0 && changed)); then
        set +e
        printf 'Smart DNS: restoring the previous service configuration.\n' >&2
        systemctl disable --now "$proxy_unit" "$resolver_unit" "$firewall_unit" >/dev/null 2>&1
        nft delete table inet mihmih_smartdns 2>/dev/null
        if [[ -d $work/previous ]]; then
            rm -rf -- "$config_dir"
            mv -- "$work/previous" "$config_dir"
        elif ((!previous)); then
            rm -rf -- "$config_dir"
        fi
        for unit in "${units[@]}"; do
            if [[ -f $work/$unit ]]; then
                cp -a -- "$work/$unit" "/etc/systemd/system/$unit"
            elif ((!previous)); then
                rm -f -- "/etc/systemd/system/$unit"
            fi
        done
        systemctl daemon-reload
        if (("${#previous_enabled[@]}")); then systemctl enable "${previous_enabled[@]}"; fi
        if (("${#previous_units[@]}")); then systemctl start "${previous_units[@]}"; fi
    fi
    rm -rf -- "$work"
    return "$exit_code"
}

render_configs() {
    python3 - "$stage" "$config_dir" "$bind_ip" "$public_ip" "$tls_domain" "${clients[@]}" <<'PY'
import ipaddress
import json
import re
import sys
from pathlib import Path

stage, config, listen, advertise, tls_domain, *clients = sys.argv[1:]
stage = Path(stage)
name_pattern = re.compile(r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)+")

def valid_domain(name):
    return len(name) <= 253 and name_pattern.fullmatch(name)

try:
    for address in (listen, advertise):
        ip = ipaddress.IPv4Address(address)
        if ip.is_unspecified or ip.is_multicast or ip.is_reserved:
            raise ValueError(f"Invalid IPv4 address {address}.")
    networks = list(ipaddress.collapse_addresses(ipaddress.IPv4Network(value) for value in clients))
    if any(network.prefixlen == 0 for network in networks):
        raise ValueError("A public allowlist is unsupported. Supply client addresses or subnets.")
    if tls_domain and not valid_domain(tls_domain):
        raise ValueError("Use a lowercase fully qualified domain as --tls-domain.")
    domains = set()
    for line in (stage / "routed-domains").read_text().splitlines():
        domain = line.partition("#")[0].strip().lower().rstrip(".")
        if not domain:
            continue
        if not valid_domain(domain):
            raise ValueError(f"Invalid routed domain {domain}.")
        domains.add(domain)
    if not domains:
        raise ValueError("The routed domain list is empty.")
    if tls_domain and any(tls_domain == d or tls_domain.endswith("." + d) for d in domains):
        raise ValueError("The TLS endpoint must be outside the routed domains.")
except (ValueError, OSError) as error:
    sys.exit(f"Smart DNS: {error}")

domains = sorted(domains)
(stage / "routed-domains").write_text("\n".join(domains) + "\n")
(stage / "domains-exact").write_text("\n".join(domains) + "\n")
(stage / "domains-suffix").write_text("".join(f".{d}\n" for d in domains))
(stage / "mosdns-domains").write_text("".join(f"domain:{d}\n" for d in domains))
(stage / "mosdns-hosts").write_text("".join(f"domain:{d} {advertise}\n" for d in domains))
(stage / "client-networks").write_text("".join(f"{network}\n" for network in networks))
(stage / "probe").write_text(domains[0] + "\n")

def plugin(tag, kind, args=None):
    result = {"tag": tag, "type": kind}
    if args is not None:
        result["args"] = args
    return result

def forward(tag, upstreams):
    return plugin(tag, "forward", {"concurrent": len(upstreams), "upstreams": upstreams})

def step(action, *matches):
    return {"exec": action, **({"matches": list(matches)} if matches else {})}

main = [
    step("$routed_hosts", "qtype 1"),
    step("accept", "has_resp"),
    step("reject 0", "qname $routed", "qtype 28 64 65"),
    step("$cache"),
    step("accept", "has_resp"),
    step("$forward_ru", "qname $ru_zones"),
    step("accept", "has_resp"),
    step("$forward_main"),
]
plugins = [
    plugin("routed", "domain_set", {"files": [f"{config}/mosdns-domains"]}),
    plugin("routed_hosts", "hosts", {"files": [f"{config}/mosdns-hosts"]}),
    plugin("ru_zones", "domain_set", {"files": [f"{config}/ru-zones"]}),
    plugin("cache", "cache", {"size": 16384, "lazy_cache_ttl": 86400}),
    forward("forward_ru", [{"addr": f"{proto}://77.88.8.8"} for proto in ("udp", "tcp")]),
    forward("forward_main", [
        {"addr": "https://1.1.1.1/dns-query"},
        {"addr": "https://8.8.8.8/dns-query"},
    ]),
    plugin("main", "sequence", main),
    plugin("plain_udp", "udp_server", {"entry": "main", "listen": f"{listen}:53"}),
    plugin("plain_tcp", "tcp_server", {"entry": "main", "listen": f"{listen}:53"}),
    plugin("origin_lookup", "udp_server", {"entry": "forward_main", "listen": "127.0.0.1:18054"}),
]

if tls_domain:
    plugins.extend([
        plugin("dot_backend", "tcp_server", {"entry": "main", "listen": "127.0.0.1:18053"}),
        plugin("doh_backend", "http_server", {
            "listen": "127.0.0.1:18443",
            "entries": [{"path": "/dns-query", "exec": "main"}],
        }),
    ])

(stage / "ru-zones").write_text("ru\nsu\nxn--p1ai\nvk.com\nok.ru\ndzen.ru\n")
# JSON is accepted as YAML by mosdns.
(stage / "mosdns.yaml").write_text(json.dumps({"log": {"level": "info"}, "plugins": plugins}, indent=2) + "\n")

allowed = ", ".join(str(network) for network in networks)
(stage / "firewall.nft").write_text(f"""add table inet mihmih_smartdns
flush table inet mihmih_smartdns
table inet mihmih_smartdns {{
    chain input {{
        type filter hook input priority -10; policy accept;
        iifname "lo" return
        ip daddr {listen} meta l4proto {{ tcp, udp }} th dport 53 ip saddr != {{ {allowed} }} drop
    }}
}}
""")

non_public = (
    f"{listen} {advertise} 0.0.0.0/8 10.0.0.0/8 100.64.0.0/10 127.0.0.0/8 "
    "169.254.0.0/16 172.16.0.0/12 192.0.0.0/24 192.0.2.0/24 192.168.0.0/16 "
    "198.18.0.0/15 198.51.100.0/24 203.0.113.0/24 224.0.0.0/4 240.0.0.0/4"
)
access = f"    tcp-request connection reject unless {{ src -f {config}/client-networks }}\n"
proxy = f"""global
    user haproxy
    group haproxy
    maxconn 1024

defaults
    mode tcp
    timeout connect 5s
    timeout client 90s
    timeout server 90s

resolvers public_dns
    nameserver origin 127.0.0.1:18054
    resolve_retries 2
    timeout resolve 2s
    timeout retry 1s
    hold valid 15s

frontend smartdns_https
    bind {listen}:443
{access}    tcp-request inspect-delay 5s
    acl routed_name req.ssl_sni -i -m str -f {config}/domains-exact
    acl routed_name req.ssl_sni -i -m end -f {config}/domains-suffix
"""

if tls_domain:
    proxy += f"""    acl doh_name req.ssl_sni -i {tls_domain}
    tcp-request content accept if {{ req.ssl_hello_type 1 }} doh_name
"""

proxy += f"""    tcp-request content do-resolve(sess.destination,public_dns,ipv4) req.ssl_sni,lower if routed_name
    tcp-request content reject if routed_name !{{ var(sess.destination) -m ip 0.0.0.0/0 }}
    tcp-request content reject if {{ var(sess.destination) -m ip {non_public} }}
    tcp-request content set-dst var(sess.destination) if routed_name
    tcp-request content accept if {{ req.ssl_hello_type 1 }} routed_name
    tcp-request content reject if {{ req.ssl_hello_type 1 }}
    tcp-request content reject if WAIT_END
"""
if tls_domain:
    proxy += "    use_backend dns_https_socket if doh_name\n"
proxy += """    default_backend sni_passthrough

backend sni_passthrough
    server origin 0.0.0.0:443
"""

if tls_domain:
    proxy += f"""
backend dns_https_socket
    server local unix@/run/mihmih-smartdns-proxy/doh.sock

frontend dns_https
    mode http
    bind unix@/run/mihmih-smartdns-proxy/doh.sock user haproxy group haproxy mode 600 ssl crt {config}/tls.pem alpn h2,http/1.1
    timeout http-request 10s
    http-request deny deny_status 404 unless {{ path /dns-query }}
    default_backend dns_http

backend dns_http
    mode http
    server resolver 127.0.0.1:18443

frontend dns_tls
    bind {listen}:853 ssl crt {config}/tls.pem
{access}    default_backend dns_tcp

backend dns_tcp
    server resolver 127.0.0.1:18053
"""

(stage / "haproxy.cfg").write_text(proxy)
PY
    probe_domain=$(cat "$stage/probe")
}

default_domains() {
    cat <<'DOMAINS'
ai.google.dev
aicode.googleapis.com
aida.googleapis.com
aisandbox-pa.googleapis.com
aistudio.google.com
aitestkitchen.withgoogle.com
alkalicore-pa.clients6.google.com
alkalimakersuite-pa.clients6.google.com
alkalimining-pa.googleapis.com
anthropic.com
antigravity-pa.googleapis.com
antigravity-unleash.goog
antigravity.google
antigravity.googleapis.com
api.fitbit.com
apis.google.com
app-measurement.com
appcatalyst.pa.googleapis.com
assistant-s3-pa.googleapis.com
bard.google.com
canva.com
cdninstagram.com
character.ai
chatgpt.com
claude.ai
claude.site
copilot.microsoft.com
daily-cloudcode-pa.googleapis.com
datastudio.google.com
deepmind.com
deepmind.google
deepseek.com
developerprofiles-pa.googleapis.com
devicecheck.googleapis.com
discord.com
discord.gg
discordapp.com
discordapp.net
dropbox.com
dropboxusercontent.com
facebook.com
fbcdn.net
figma.com
firebaseinstallations.googleapis.com
firebaselogging-pa.googleapis.com
firebasemessaging.googleapis.com
firebasestorage.googleapis.com
fitbit-pa.googleapis.com
fitbit.google.com
fitbitvestibuleshim-pa.googleapis.com
flow.google
flow.google.com
flowmusic.app
geller-pa.googleapis.com
gemini.google
gemini.google.com
geminiweb-pa.clients.google.com
geminiweb-pa.clients6.google.com
generativeai.google
generativelanguage.googleapis.com
grok.com
huggingface.co
identitytoolkit.googleapis.com
instagram.com
jules.google
jules.google.com
kagi.com
labs.google
labs.google.com
labstailwind.pa.googleapis.com
licdn.com
linkedin.com
lookerstudio.google.com
makersuite.google.com
medium.com
messenger.com
midjourney.com
miro.com
notebook-pa.googleapis.com
notebook.google
notebook.google.com
notebooklm-pa.googleapis.com
notebooklm.google
notebooklm.google.com
notion.com
notion.page
notion.site
notion.so
o.pki.goog
oaistatic.com
oaiusercontent.com
opal.google
opal.google.com
opal.withgoogle.com
openai.com
people-pa.clients6.google.com
perplexity.ai
playground.google
poe.com
pplx.ai
proactivebackend-pa.googleapis.com
redd.it
reddit.com
redditmedia.com
redditstatic.com
robinfrontend-pa.googleapis.com
scdn.co
securetoken.googleapis.com
signaler-pa.clients6.google.com
slack-edge.com
slack.com
sora.com
spotify.com
stitch.withgoogle.com
t.co
twimg.com
twitter.com
waa-pa.clients6.google.com
webchannel-alkalimakersuite-pa.clients6.google.com
x.ai
x.com
zoom.us
DOMAINS
}

main "$@"
