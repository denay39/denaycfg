{ config, lib, pkgs, ... }:

let
  domain = "kror.net";
  idHost = "id.${domain}";
  hsHost = "hs.${domain}";
  jellyfinHost = "jellyfin.${domain}";
  sonarrHost = "sonarr.${domain}";
  qbtHost = "qbt.${domain}";
  prowlarrHost = "prowlarr.${domain}";
  vaultHost = "vault.${domain}";
  syncHost = "sync.${domain}";
  tailnetDomain = "ts.${domain}";

  pocketIdPort = 1411;
  headscalePort = 8085;
  jellyfinPort = 8096;
  sonarrPort = config.services.sonarr.settings.server.port;
  qbtPort = config.services.qbittorrent.webuiPort;
  prowlarrPort = config.services.prowlarr.settings.server.port;
  vaultPort = config.services.vaultwarden.config.ROCKET_PORT;
  syncPort = config.services.vaultSync.port;
  oauth2ProxyPort = 4180;

  oidcDir = "/var/lib/oidc";
  pocketIdEncKey = "${oidcDir}/pocket-id-encryption.key";
  pocketIdApiKey = "${oidcDir}/pocket-id-api.key";
  oauth2CookieSecret = "${oidcDir}/oauth2-proxy-cookie-secret";
  headscaleSecret = "${oidcDir}/headscale-secret";
  jellyfinSecret = "${oidcDir}/jellyfin-secret";
  qbtSecret = "${oidcDir}/qbittorrent-secret";
  sonarrSecret = "${oidcDir}/sonarr-secret";
  sonarrEnv = "${oidcDir}/sonarr.env";
  prowlarrEnv = "${oidcDir}/prowlarr.env";
  acmeEnv = "/etc/traefik/acme.env";

  pocketIdInitScript = pkgs.writeShellScript "pocket-id-init" ''
    set -eu
    ${pkgs.coreutils}/bin/install -d -m 0751 -o root -g root ${lib.escapeShellArg oidcDir}
    if [ ! -e ${lib.escapeShellArg pocketIdEncKey} ]; then
      umask 0377
      ${pkgs.openssl}/bin/openssl rand -base64 32 | ${pkgs.coreutils}/bin/tr -d '\n' > ${lib.escapeShellArg pocketIdEncKey}.tmp
      ${pkgs.coreutils}/bin/mv -f ${lib.escapeShellArg pocketIdEncKey}.tmp ${lib.escapeShellArg pocketIdEncKey}
    fi
    if [ ! -e ${lib.escapeShellArg pocketIdApiKey} ]; then
      umask 0377
      ${pkgs.openssl}/bin/openssl rand -hex 32 | ${pkgs.coreutils}/bin/tr -d '\n' > ${lib.escapeShellArg pocketIdApiKey}.tmp
      ${pkgs.coreutils}/bin/mv -f ${lib.escapeShellArg pocketIdApiKey}.tmp ${lib.escapeShellArg pocketIdApiKey}
    fi
    if [ ! -e ${lib.escapeShellArg oauth2CookieSecret} ]; then
      umask 0377
      ${pkgs.openssl}/bin/openssl rand -base64 32 | ${pkgs.coreutils}/bin/tr '+/' '-_' | ${pkgs.coreutils}/bin/tr -d '\n' > ${lib.escapeShellArg oauth2CookieSecret}.tmp
      ${pkgs.coreutils}/bin/mv -f ${lib.escapeShellArg oauth2CookieSecret}.tmp ${lib.escapeShellArg oauth2CookieSecret}
    fi
    if [ ! -e ${lib.escapeShellArg prowlarrEnv} ]; then
      umask 0377
      printf 'PROWLARR__AUTH__APIKEY=%s\n' "$(${pkgs.openssl}/bin/openssl rand -hex 16)" > ${lib.escapeShellArg prowlarrEnv}.tmp
      ${pkgs.coreutils}/bin/mv -f ${lib.escapeShellArg prowlarrEnv}.tmp ${lib.escapeShellArg prowlarrEnv}
    fi
  '';

  oidcProvisionScript = pkgs.writers.writePython3 "oidc-provision" { } ''
    import json
    import os
    import shutil
    import sys
    import time
    import urllib.error
    import urllib.request

    OPENER = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    BASE_URL = "http://127.0.0.1:${toString pocketIdPort}"
    API_KEY_FILE = ${builtins.toJSON pocketIdApiKey}
    SONARR_SECRET = ${builtins.toJSON sonarrSecret}
    SONARR_ENV = ${builtins.toJSON sonarrEnv}
    SONARR_USER = ${builtins.toJSON config.services.sonarr.user}
    SONARR_GROUP = ${builtins.toJSON config.services.sonarr.group}

    GROUPS = [
        ("admins", "Admins"),
        ("jellyfin-admin", "Jellyfin Admins"),
        ("jellyfin-users", "Jellyfin Users"),
    ]

    CLIENTS = [
        {
            "id": "headscale",
            "name": "Headscale",
            "callbackURLs": ["https://${hsHost}/oidc/callback"],
            "launchURL": "https://${hsHost}",
            "pkceEnabled": True,
            "skipConsent": True,
            "isGroupRestricted": True,
            "allowed_groups": ["admins"],
            "secret_file": ${builtins.toJSON headscaleSecret},
            "owner": ${builtins.toJSON config.services.headscale.user},
            "group": ${builtins.toJSON config.services.headscale.group},
        },
        {
            "id": "sonarr",
            "name": "Sonarr",
            "callbackURLs": ["https://${sonarrHost}/signin-oidc"],
            "logoutCallbackURLs": [
                "https://${sonarrHost}/signout-callback-oidc"
            ],
            "launchURL": "https://${sonarrHost}",
            "pkceEnabled": True,
            "skipConsent": True,
            "isGroupRestricted": True,
            "allowed_groups": ["admins"],
            "secret_file": SONARR_SECRET,
            "owner": "root",
            "group": "root",
        },
        {
            "id": "jellyfin",
            "name": "Jellyfin",
            "callbackURLs": [
                "https://${jellyfinHost}/sso/OIDC/Callback/pocketid"
            ],
            "backchannelLogoutURL": (
                "https://${jellyfinHost}/sso/OIDC/BackchannelLogout/pocketid"
            ),
            "launchURL": "https://${jellyfinHost}",
            "pkceEnabled": True,
            "skipConsent": True,
            "isGroupRestricted": True,
            "allowed_groups": ["jellyfin-admin", "jellyfin-users"],
            "secret_file": ${builtins.toJSON jellyfinSecret},
            "owner": ${builtins.toJSON config.services.jellyfin.user},
            "group": ${builtins.toJSON config.services.jellyfin.group},
        },
        {
            "id": "qbittorrent",
            "name": "qBittorrent",
            "callbackURLs": ["https://${qbtHost}/oauth2/callback"],
            "launchURL": "https://${qbtHost}",
            "pkceEnabled": True,
            "skipConsent": True,
            "isGroupRestricted": True,
            "allowed_groups": ["admins"],
            "secret_file": ${builtins.toJSON qbtSecret},
            "owner": "root",
            "group": "root",
        },
    ]


    def request(path, method="GET", headers=None, payload=None):
        data = None
        req_headers = dict(headers or {})
        if payload is not None:
            data = json.dumps(payload).encode("utf-8")
            req_headers.setdefault("Content-Type", "application/json")
        req = urllib.request.Request(
            f"{BASE_URL}{path}",
            data=data,
            headers=req_headers,
            method=method,
        )
        with OPENER.open(req, timeout=10) as resp:
            body = resp.read().decode("utf-8")
            return resp.status, (json.loads(body) if body else None)


    def wait_health(timeout=60):
        deadline = time.monotonic() + timeout
        last_err = None
        while time.monotonic() < deadline:
            try:
                status, _ = request("/healthz")
                if 200 <= status < 300:
                    return
            except Exception as exc:
                last_err = exc
            time.sleep(1)
        raise RuntimeError(f"Pocket ID healthz timed out: {last_err}")


    def write_secret(path, content, owner, group):
        tmp = f"{path}.tmp"
        fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o400)
        try:
            os.write(fd, content.encode("utf-8"))
        finally:
            os.close(fd)
        shutil.chown(tmp, owner, group)
        os.chmod(tmp, 0o400)
        os.replace(tmp, path)


    def ensure_groups(headers):
        _, body = request(
            "/api/user-groups?pagination[limit]=100", headers=headers
        )
        groups = {g["name"]: g["id"] for g in (body or {}).get("data") or []}
        for name, friendly in GROUPS:
            if name not in groups:
                _, created = request(
                    "/api/user-groups",
                    method="POST",
                    headers=headers,
                    payload={"name": name, "friendlyName": friendly},
                )
                groups[name] = created["id"]
        return groups


    def ensure_clients(headers, groups):
        skip = {"secret_file", "owner", "group", "allowed_groups"}
        for spec in CLIENTS:
            cid = spec["id"]
            client = None
            try:
                _, client = request(
                    f"/api/oidc/clients/{cid}", headers=headers
                )
            except urllib.error.HTTPError as exc:
                if exc.code != 404:
                    raise

            payload = {k: v for k, v in spec.items() if k not in skip}
            if client is None:
                _, client = request(
                    "/api/oidc/clients",
                    method="POST",
                    headers=headers,
                    payload=payload,
                )
            elif not client.get("isGroupRestricted"):
                _, client = request(
                    f"/api/oidc/clients/{cid}",
                    method="PUT",
                    headers=headers,
                    payload=payload,
                )

            allowed = [groups[g] for g in spec["allowed_groups"]]
            if not (client.get("allowedUserGroups") or []):
                request(
                    f"/api/oidc/clients/{cid}/allowed-user-groups",
                    method="PUT",
                    headers=headers,
                    payload={"userGroupIds": allowed},
                )

            secret_file = spec["secret_file"]
            if not os.path.exists(secret_file):
                _, res = request(
                    f"/api/oidc/clients/{cid}/secrets",
                    method="POST",
                    headers=headers,
                    payload={},
                )
                write_secret(
                    secret_file, res["secret"], spec["owner"], spec["group"]
                )


    def setup_pending():
        try:
            status, _ = request("/api/signup/setup")
            return 200 <= status < 300
        except urllib.error.HTTPError:
            return False


    def sync_admin_bindings(headers, groups):
        with open(SONARR_SECRET, "r", encoding="utf-8") as fh:
            sonarr_secret = fh.read().strip()

        admin = None
        if not setup_pending():
            _, users_body = request(
                "/api/users?pagination[limit]=50", headers=headers
            )
            users = (users_body or {}).get("data") or []
            admin = next(
                (
                    u
                    for u in users
                    if u.get("isAdmin")
                    and not u.get("disabled")
                    and u.get("displayName") != "Static API User"
                ),
                None,
            )

        lines = [f"SONARR__AUTH__OIDCCLIENTSECRET={sonarr_secret}"]
        if admin is not None:
            admin_id = admin["id"]
            lines.extend(
                [
                    "SONARR__AUTH__METHOD=Oidc",
                    "SONARR__AUTH__REQUIRED=Enabled",
                    f"SONARR__AUTH__OIDCUSERIDENTIFIER={admin_id}",
                ]
            )
            current_ids = [g["id"] for g in (admin.get("userGroups") or [])]
            changed = False
            if groups["admins"] not in current_ids:
                current_ids.append(groups["admins"])
                changed = True
            jf_ids = {groups["jellyfin-admin"], groups["jellyfin-users"]}
            if not (set(current_ids) & jf_ids):
                current_ids.append(groups["jellyfin-admin"])
                changed = True
            if changed:
                request(
                    f"/api/users/{admin_id}/user-groups",
                    method="PUT",
                    headers=headers,
                    payload={"userGroupIds": current_ids},
                )

        write_secret(
            SONARR_ENV, "\n".join(lines) + "\n", SONARR_USER, SONARR_GROUP
        )


    def main():
        wait_health()
        with open(API_KEY_FILE, "r", encoding="utf-8") as fh:
            api_key = fh.read().strip()
        headers = {"X-API-KEY": api_key}
        groups = ensure_groups(headers)
        ensure_clients(headers, groups)
        sync_admin_bindings(headers, groups)


    if __name__ == "__main__":
        try:
            main()
        except urllib.error.HTTPError as exc:
            body = exc.read().decode("utf-8", errors="replace")
            print(f"HTTP {exc.code} on {exc.url}: {body}", file=sys.stderr)
            raise
  '';
in
{
  networking.hosts."127.0.0.1" = [
    idHost
    hsHost
    jellyfinHost
    sonarrHost
    qbtHost
    prowlarrHost
    vaultHost
    syncHost
  ];

  networking.firewall = {
    allowedTCPPorts = [
      80
      443
    ];
    interfaces.${config.services.tailscale.interfaceName}.allowedTCPPorts = [
      22
      443
    ];
  };

  environment.systemPackages = [ pkgs.headscale ];

  services.traefik = {
    enable = true;
    environmentFiles = [ acmeEnv ];
    staticConfigOptions = {
      entryPoints = {
        web = {
          address = ":80";
          transport.respondingTimeouts = {
            readTimeout = "10s";
            writeTimeout = "10s";
            idleTimeout = "30s";
          };
          http.redirections.entryPoint = {
            to = "websecure";
            scheme = "https";
          };
        };
        websecure = {
          address = ":443";
          http.tls = {
            certResolver = "letsencrypt";
            domains = [
              {
                main = domain;
                sans = [ "*.${domain}" ];
              }
            ];
          };
        };
      };
      certificatesResolvers.letsencrypt.acme = {
        email = "$ACME_EMAIL";
        storage = "${config.services.traefik.dataDir}/acme.json";
        dnsChallenge = {
          provider = "njalla";
          propagation = {
            disableChecks = true;
            delayBeforeChecks = "30s";
          };
        };
      };
    };
    dynamicConfigOptions = {
      tls.options.default = {
        minVersion = "VersionTLS12";
        sniStrict = true;
      };
      http = {
        middlewares = {
          private-only.ipAllowList.sourceRange = [
            "127.0.0.1/32"
            "10.0.0.0/8"
            "172.16.0.0/12"
            "192.168.0.0/16"
            "100.64.0.0/10"
          ];
          public-ratelimit.rateLimit = {
            average = 20;
            burst = 40;
            period = "1s";
          };
          public-inflight.inFlightReq.amount = 32;
          security-headers.headers = {
            stsSeconds = 31536000;
            stsIncludeSubdomains = true;
            contentTypeNosniff = true;
            referrerPolicy = "same-origin";
          };
          oidc-forward-auth.forwardAuth = {
            address = "http://127.0.0.1:${toString oauth2ProxyPort}/";
            trustForwardHeader = true;
          };
        };
        routers = {
          pocket-id = {
            rule = "Host(`${idHost}`)";
            entryPoints = [ "websecure" ];
            middlewares = [
              "public-ratelimit"
              "public-inflight"
              "security-headers"
            ];
            service = "pocket-id";
          };
          headscale = {
            rule = "Host(`${hsHost}`)";
            entryPoints = [ "websecure" ];
            middlewares = [
              "public-ratelimit"
              "security-headers"
            ];
            service = "headscale";
          };
          jellyfin = {
            rule = "Host(`${jellyfinHost}`)";
            entryPoints = [ "websecure" ];
            middlewares = [
              "private-only"
              "security-headers"
            ];
            service = "jellyfin";
          };
          sonarr = {
            rule = "Host(`${sonarrHost}`)";
            entryPoints = [ "websecure" ];
            middlewares = [
              "private-only"
              "security-headers"
            ];
            service = "sonarr";
          };
          qbt-oauth2 = {
            rule = "Host(`${qbtHost}`) && PathPrefix(`/oauth2`)";
            entryPoints = [ "websecure" ];
            middlewares = [
              "private-only"
              "security-headers"
            ];
            service = "oauth2-proxy";
          };
          qbittorrent = {
            rule = "Host(`${qbtHost}`)";
            entryPoints = [ "websecure" ];
            middlewares = [
              "private-only"
              "security-headers"
              "oidc-forward-auth"
            ];
            service = "qbittorrent";
          };
          prowlarr = {
            rule = "Host(`${prowlarrHost}`)";
            entryPoints = [ "websecure" ];
            middlewares = [
              "private-only"
              "security-headers"
              "oidc-forward-auth"
            ];
            service = "prowlarr";
          };
          vaultwarden = {
            rule = "Host(`${vaultHost}`)";
            entryPoints = [ "websecure" ];
            middlewares = [
              "private-only"
              "security-headers"
            ];
            service = "vaultwarden";
          };
          vault-sync = {
            rule = "Host(`${syncHost}`)";
            entryPoints = [ "websecure" ];
            middlewares = [
              "private-only"
              "security-headers"
            ];
            service = "vault-sync";
          };
        };
        services = {
          pocket-id.loadBalancer.servers = [
            { url = "http://127.0.0.1:${toString pocketIdPort}"; }
          ];
          headscale.loadBalancer.servers = [
            { url = "http://127.0.0.1:${toString headscalePort}"; }
          ];
          jellyfin.loadBalancer.servers = [
            { url = "http://127.0.0.1:${toString jellyfinPort}"; }
          ];
          sonarr.loadBalancer.servers = [
            { url = "http://127.0.0.1:${toString sonarrPort}"; }
          ];
          oauth2-proxy.loadBalancer.servers = [
            { url = "http://127.0.0.1:${toString oauth2ProxyPort}"; }
          ];
          qbittorrent.loadBalancer.servers = [
            { url = "http://127.0.0.1:${toString qbtPort}"; }
          ];
          prowlarr.loadBalancer.servers = [
            { url = "http://127.0.0.1:${toString prowlarrPort}"; }
          ];
          vaultwarden.loadBalancer.servers = [
            { url = "http://127.0.0.1:${toString vaultPort}"; }
          ];
          vault-sync.loadBalancer.servers = [
            { url = "http://127.0.0.1:${toString syncPort}"; }
          ];
        };
      };
    };
  };

  services.pocket-id = {
    enable = true;
    settings = {
      APP_URL = "https://${idHost}";
      HOST = "127.0.0.1";
      PORT = pocketIdPort;
      TRUST_PROXY = true;
      ANALYTICS_DISABLED = true;
      VERSION_CHECK_DISABLED = true;
      ALLOW_INSECURE_CALLBACK_URLS = false;
    };
    credentials = {
      ENCRYPTION_KEY = pocketIdEncKey;
      STATIC_API_KEY = pocketIdApiKey;
    };
  };

  services.headscale = {
    enable = true;
    address = "127.0.0.1";
    port = headscalePort;
    settings = {
      server_url = "https://${hsHost}";
      dns = {
        magic_dns = true;
        base_domain = tailnetDomain;
        override_local_dns = false;
        extra_records = [
          {
            name = jellyfinHost;
            type = "A";
            value = "100.64.0.1";
          }
          {
            name = sonarrHost;
            type = "A";
            value = "100.64.0.1";
          }
          {
            name = qbtHost;
            type = "A";
            value = "100.64.0.1";
          }
          {
            name = prowlarrHost;
            type = "A";
            value = "100.64.0.1";
          }
          {
            name = vaultHost;
            type = "A";
            value = "100.64.0.1";
          }
          {
            name = syncHost;
            type = "A";
            value = "100.64.0.1";
          }
        ];
      };
      oidc = {
        only_start_if_oidc_is_available = false;
        issuer = "https://${idHost}";
        client_id = "headscale";
        client_secret_path = headscaleSecret;
        scope = [
          "openid"
          "profile"
          "email"
        ];
        pkce = {
          enabled = true;
          method = "S256";
        };
      };
    };
  };

  services.tailscale = {
    enable = true;
    openFirewall = true;
    disableUpstreamLogging = true;
  };

  systemd.services.traefik = {
    after = [ "mihomo.service" ];
    onFailure = [ "notify-failure@%n.service" ];
    unitConfig.ConditionPathExists = acmeEnv;
  };

  systemd.paths.traefik-acme-ready = {
    description = "Start Traefik once ACME credentials exist";
    wantedBy = [ "multi-user.target" ];
    pathConfig = {
      PathExists = acmeEnv;
      Unit = "traefik-acme-ready.service";
    };
  };

  systemd.services.traefik-acme-ready = {
    description = "Trigger Traefik startup once ACME credentials exist";
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = "${pkgs.systemd}/bin/systemctl start --no-block traefik.service oauth2-proxy.service";
    };
  };

  systemd.services.pocket-id-init = {
    description = "Initialize local Pocket ID and OIDC runtime keys";
    before = [ "pocket-id.service" ];
    requiredBy = [ "pocket-id.service" ];
    after = [ "local-fs.target" ];
    onFailure = [ "notify-failure@%n.service" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = pocketIdInitScript;
    };
  };

  systemd.services.pocket-id = {
    after = [ "mihomo.service" ];
    onFailure = [ "notify-failure@%n.service" ];
  };

  systemd.services.oidc-provision = {
    description = "Provision Pocket ID groups, OIDC clients, and local secrets";
    wantedBy = [ "multi-user.target" ];
    wants = [ "pocket-id.service" ];
    after = [ "pocket-id.service" ];
    before = [
      "headscale.service"
      "sonarr.service"
      "jellyfin.service"
      "oauth2-proxy.service"
    ];
    onFailure = [ "notify-failure@%n.service" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      TimeoutStartSec = "120s";
      ExecStart = oidcProvisionScript;
    };
  };

  systemd.services.headscale = {
    wants = [ "oidc-provision.service" ];
    after = [
      "mihomo.service"
      "oidc-provision.service"
    ];
    onFailure = [ "notify-failure@%n.service" ];
  };

  systemd.services.tailscaled = {
    after = [ "mihomo.service" ];
    onFailure = [ "notify-failure@%n.service" ];
  };
}
