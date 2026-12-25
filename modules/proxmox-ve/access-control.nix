{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.proxmox-ve;
  ac = cfg.accessControl;

  oidcRealmType = lib.types.submodule {
    options = {
      issuerUrl = lib.mkOption {
        type = lib.types.str;
        example = "https://auth.sokoly.systems/auth/v1/";
        description = ''
          OIDC Issuer URL. Must byte-match the `issuer` field in the IdP's
          discovery document (including any trailing slash).
        '';
      };
      clientId = lib.mkOption {
        type = lib.types.str;
        default = "proxmox";
        description = "OIDC Client ID.";
      };
      clientKeyFile = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = ''
          Optional runtime path to a file containing the confidential client
          secret. Leave null for a public PKCE (S256) client.
        '';
      };
      usernameClaim = lib.mkOption {
        type = lib.types.str;
        default = "email";
        description = "OIDC claim used to construct `<claim>@<realm>`. Immutable after realm creation.";
      };
      scopes = lib.mkOption {
        type = lib.types.str;
        default = "openid email profile groups";
        description = "Space-separated OIDC scopes requested at authorize time.";
      };
      prompt = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = "login";
        description = "Optional OIDC `prompt` parameter (e.g. `login`).";
      };
      autocreate = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Automatically create Proxmox user entries on first OIDC login.";
      };
      groupsClaim = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = "groups";
        description = "OIDC claim supplying group memberships (PVE appends `-<realm>` to each name).";
      };
      groupsAutocreate = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = ''
          Whether to auto-create unknown PVE groups from the OIDC claim.
          Keep false to intersect against only explicitly declared PVE groups.
        '';
      };
      groupsOverwrite = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = ''
          Overwrite the user's PVE group memberships on every login so
          removing a group at the IdP revokes Proxmox privileges.
        '';
      };
      queryUserinfo = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Query the OIDC userinfo endpoint for additional claims.";
      };
      default = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = "Set as the default login realm in the Proxmox Web UI.";
      };
      comment = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "Optional description of the realm.";
      };
    };
  };

  groupType = lib.types.submodule {
    options.comment = lib.mkOption {
      type = lib.types.str;
      default = "";
      description = "Description for the Proxmox group.";
    };
  };

  roleType = lib.types.submodule {
    options.privs = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "List of Proxmox privileges granted by this custom role.";
    };
  };

  poolType = lib.types.submodule {
    options.comment = lib.mkOption {
      type = lib.types.str;
      default = "";
      description = "Description for the Proxmox resource pool.";
    };
  };

  aclType = lib.types.submodule {
    options = {
      path = lib.mkOption {
        type = lib.types.str;
        example = "/";
        description = "Proxmox ACL path (e.g. `/`, `/vms`, `/storage`, `/pool/team-a`).";
      };
      roles = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        description = "Role names to grant at `path`.";
      };
      groups = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        description = "Group names receiving these roles.";
      };
      users = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        description = "User IDs (e.g. `user@realm`) receiving these roles.";
      };
      propagate = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Propagate ACL down to child paths.";
      };
    };
  };

  enabled =
    ac.oidcRealms != { } || ac.groups != { } || ac.roles != { } || ac.pools != { } || ac.acls != [ ];

  specJson = pkgs.writeText "pve-access-control.json" (builtins.toJSON ac);

  syncScript = pkgs.writeShellApplication {
    name = "pve-access-control-sync";
    runtimeInputs = [
      cfg.package
      pkgs.coreutils
      pkgs.gnugrep
      pkgs.jq
    ];
    text = ''
      spec=${specJson}

      echo "pve-access-control: reconciling roles"
      existing_roles="$(pveum role list --output-format json | jq -r '.[].roleid')"
      while IFS= read -r role; do
        [ -n "$role" ] || continue
        privs="$(jq -r --arg r "$role" '.roles[$r].privs | join(",")' "$spec")"
        if printf '%s\n' "$existing_roles" | grep -Fxq "$role"; then
          pveum role modify "$role" --privs "$privs"
        else
          pveum role add "$role" --privs "$privs"
        fi
      done < <(jq -r '.roles | keys[]' "$spec")

      echo "pve-access-control: reconciling groups"
      existing_groups="$(pveum group list --output-format json | jq -r '.[].groupid')"
      while IFS= read -r group; do
        [ -n "$group" ] || continue
        comment="$(jq -r --arg g "$group" '.groups[$g].comment // ""' "$spec")"
        if printf '%s\n' "$existing_groups" | grep -Fxq "$group"; then
          pveum group modify "$group" --comment "$comment"
        else
          pveum group add "$group" --comment "$comment"
        fi
      done < <(jq -r '.groups | keys[]' "$spec")

      echo "pve-access-control: reconciling pools"
      existing_pools="$(pvesh get /pools --output-format json | jq -r '.[].poolid')"
      while IFS= read -r pool; do
        [ -n "$pool" ] || continue
        comment="$(jq -r --arg p "$pool" '.pools[$p].comment // ""' "$spec")"
        if printf '%s\n' "$existing_pools" | grep -Fxq "$pool"; then
          pvesh set "/pools/$pool" --comment "$comment"
        else
          pvesh create /pools --poolid "$pool" --comment "$comment"
        fi
      done < <(jq -r '.pools | keys[]' "$spec")

      echo "pve-access-control: reconciling OIDC realms"
      existing_realms="$(pveum realm list --output-format json | jq -r '.[].realm')"
      while IFS= read -r realm; do
        [ -n "$realm" ] || continue

        issuer_url="$(jq -r --arg r "$realm" '.oidcRealms[$r].issuerUrl' "$spec")"
        client_id="$(jq -r --arg r "$realm" '.oidcRealms[$r].clientId' "$spec")"
        client_key_file="$(jq -r --arg r "$realm" '.oidcRealms[$r].clientKeyFile // ""' "$spec")"
        username_claim="$(jq -r --arg r "$realm" '.oidcRealms[$r].usernameClaim' "$spec")"
        scopes="$(jq -r --arg r "$realm" '.oidcRealms[$r].scopes' "$spec")"
        prompt="$(jq -r --arg r "$realm" '.oidcRealms[$r].prompt // ""' "$spec")"
        autocreate="$(jq -r --arg r "$realm" 'if .oidcRealms[$r].autocreate then "1" else "0" end' "$spec")"
        groups_claim="$(jq -r --arg r "$realm" '.oidcRealms[$r].groupsClaim // ""' "$spec")"
        groups_autocreate="$(jq -r --arg r "$realm" 'if .oidcRealms[$r].groupsAutocreate then "1" else "0" end' "$spec")"
        groups_overwrite="$(jq -r --arg r "$realm" 'if .oidcRealms[$r].groupsOverwrite then "1" else "0" end' "$spec")"
        query_userinfo="$(jq -r --arg r "$realm" 'if .oidcRealms[$r].queryUserinfo then "1" else "0" end' "$spec")"
        is_default="$(jq -r --arg r "$realm" 'if .oidcRealms[$r].default then "1" else "0" end' "$spec")"
        comment="$(jq -r --arg r "$realm" '.oidcRealms[$r].comment // ""' "$spec")"

        args=(
          --issuer-url "$issuer_url"
          --client-id "$client_id"
          --autocreate "$autocreate"
          --scopes "$scopes"
          --groups-autocreate "$groups_autocreate"
          --groups-overwrite "$groups_overwrite"
          --query-userinfo "$query_userinfo"
          --default "$is_default"
        )

        if [ -n "$prompt" ]; then
          args+=(--prompt "$prompt")
        fi
        if [ -n "$groups_claim" ]; then
          args+=(--groups-claim "$groups_claim")
        fi
        if [ -n "$comment" ]; then
          args+=(--comment "$comment")
        fi
        if [ -n "$client_key_file" ]; then
          if [ ! -r "$client_key_file" ]; then
            echo "pve-access-control: clientKeyFile '$client_key_file' for realm '$realm' is not readable" >&2
            exit 1
          fi
          client_key="$(tr -d '\r\n' < "$client_key_file")"
          args+=(--client-key "$client_key")
        fi

        if printf '%s\n' "$existing_realms" | grep -Fxq "$realm"; then
          # username-claim is fixed at realm creation; PVE rejects it on modify.
          pveum realm modify "$realm" "''${args[@]}"
          echo "  modified realm '$realm'"
        else
          pveum realm add "$realm" --type openid --username-claim "$username_claim" "''${args[@]}"
          echo "  created realm '$realm'"
        fi
      done < <(jq -r '.oidcRealms | keys[]' "$spec")

      echo "pve-access-control: reconciling ACLs"
      acl_count="$(jq -r '.acls | length' "$spec")"
      for ((i = 0; i < acl_count; i++)); do
        path="$(jq -r --argjson i "$i" '.acls[$i].path' "$spec")"
        roles="$(jq -r --argjson i "$i" '.acls[$i].roles | join(",")' "$spec")"
        groups="$(jq -r --argjson i "$i" '.acls[$i].groups | join(",")' "$spec")"
        users="$(jq -r --argjson i "$i" '.acls[$i].users | join(",")' "$spec")"
        propagate="$(jq -r --argjson i "$i" 'if .acls[$i].propagate then "1" else "0" end' "$spec")"

        acl_args=(--roles "$roles" --propagate "$propagate")
        if [ -n "$groups" ]; then
          acl_args+=(--groups "$groups")
        fi
        if [ -n "$users" ]; then
          acl_args+=(--users "$users")
        fi
        pveum acl modify "$path" "''${acl_args[@]}"
      done

      echo "pve-access-control: done"
    '';
  };
in
{
  options.services.proxmox-ve.accessControl = {
    oidcRealms = lib.mkOption {
      type = lib.types.attrsOf oidcRealmType;
      default = { };
      description = "Declarative OpenID Connect authentication realms.";
    };

    groups = lib.mkOption {
      type = lib.types.attrsOf groupType;
      default = { };
      description = "Declarative Proxmox VE groups.";
    };

    roles = lib.mkOption {
      type = lib.types.attrsOf roleType;
      default = { };
      description = "Declarative custom Proxmox VE roles.";
    };

    pools = lib.mkOption {
      type = lib.types.attrsOf poolType;
      default = { };
      description = "Declarative Proxmox VE resource pools.";
    };

    acls = lib.mkOption {
      type = lib.types.listOf aclType;
      default = [ ];
      description = "Declarative Proxmox VE ACL grants.";
    };
  };

  config = lib.mkIf (cfg.enable && enabled) {
    systemd.services.pve-access-control-sync = {
      description = "Reconcile Proxmox VE OIDC realms, groups, roles, pools, and ACLs";
      wantedBy = [ "multi-user.target" ];
      after = [
        "pve-cluster.service"
        "pvedaemon.service"
      ];
      requires = [ "pve-cluster.service" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = lib.getExe syncScript;
      };
    };
  };
}
