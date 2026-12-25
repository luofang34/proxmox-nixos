{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.proxmox-ve;
  mappings = cfg.pciMappings;

  deviceType = lib.types.submodule {
    options = {
      path = lib.mkOption {
        type = lib.types.strMatching "[0-9a-fA-F]{4}:[0-9a-fA-F]{2}:[0-9a-fA-F]{2}\\.[0-7]";
        example = "0000:41:00.1";
        description = ''
          Full PCI path (domain:bus:device.function) of the physical
          device or SR-IOV virtual function. This is the stable identity:
          the IOMMU group number it lands in is resolved live at activation,
          never pinned, so kernel/firmware re-enumeration self-heals.
        '';
      };
      id = lib.mkOption {
        type = lib.types.strMatching "[0-9a-fA-F]{4}:[0-9a-fA-F]{4}";
        example = "15b3:1004";
        description = "PCI vendor:device id, e.g. from `lspci -n`.";
      };
      subsystemId = lib.mkOption {
        type = lib.types.nullOr (lib.types.strMatching "[0-9a-fA-F]{4}:[0-9a-fA-F]{4}");
        default = null;
        example = "15b3:61b0";
        description = "Optional PCI subsystem vendor:device id.";
      };
    };
  };

  mappingType = lib.types.submodule {
    options = {
      description = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "Optional free-form description written into pci.cfg.";
      };
      devices = lib.mkOption {
        type = lib.types.listOf deviceType;
        default = [ ];
        description = ''
          Devices that back this resource mapping. Any one is an
          interchangeable target for a guest's `hostpciN: mapping=<name>`.
        '';
      };
    };
  };

  manifest = pkgs.writeText "pci-mappings.json" (builtins.toJSON mappings);

  syncScript = pkgs.writeShellApplication {
    name = "pve-pci-mapping-sync";
    runtimeInputs = [
      pkgs.jq
      pkgs.coreutils
    ];
    text = ''
      manifest=${manifest}
      node=${lib.escapeShellArg config.networking.hostName}
      fail_on_missing=${if cfg.pciMappingFailOnMissing then "1" else "0"}
      out=/etc/pve/mapping/pci.cfg
      tmp=/etc/pve/mapping/.pci.cfg.tmp

      resolve_group() {
        local path="$1" link grp
        link="/sys/bus/pci/devices/$path/iommu_group"
        if [ -e "$link" ]; then
          grp="$(readlink -f "$link")"
          basename "$grp"
        fi
      }

      missing=0
      output=""

      while IFS= read -r name; do
        [ -n "$name" ] || continue
        block=""
        resolved=0

        while IFS=$'\t' read -r path dev_id subsys_id; do
          [ -n "$path" ] || continue
          grp="$(resolve_group "$path")"
          if [ -z "$grp" ]; then
            echo "pve-pci-mapping: device $path (mapping '$name') not present or has no IOMMU group on $node, omitting" >&2
            missing=1
            continue
          fi
          line="\tmap id=$dev_id,iommugroup=$grp,node=$node,path=$path"
          if [ -n "$subsys_id" ]; then
            line="$line,subsystem-id=$subsys_id"
          fi
          block="$block$line\n"
          resolved=$((resolved + 1))
        done < <(jq -r --arg name "$name" '.[$name].devices[] | [.path, .id, (.subsystemId // "")] | @tsv' "$manifest")

        if [ "$resolved" -eq 0 ]; then
          echo "pve-pci-mapping: mapping '$name' has no resolved devices on $node, omitting section" >&2
          continue
        fi

        desc="$(jq -r --arg name "$name" '.[$name].description // ""' "$manifest")"
        section="$name\n"
        if [ -n "$desc" ]; then
          section="$section\tdescription $desc\n"
        fi
        section="$section$block"

        if [ -n "$output" ]; then
          output="$output\n$section"
        else
          output="$section"
        fi
      done < <(jq -r 'keys[]' "$manifest")

      mkdir -p /etc/pve/mapping
      printf '%b' "$output" > "$tmp"
      mv -f "$tmp" "$out"
      echo "pve-pci-mapping: wrote $out (resolved live IOMMU groups)"

      if [ "$missing" -ne 0 ] && [ "$fail_on_missing" -eq 1 ]; then
        exit 1
      fi
    '';
  };
in
{
  options.services.proxmox-ve = {
    pciMappings = lib.mkOption {
      type = lib.types.attrsOf mappingType;
      default = { };
      example = lib.literalExpression ''
        {
          mellanox-ib = {
            description = "ConnectX SR-IOV IB VFs";
            devices = [
              { path = "0000:41:00.1"; id = "15b3:1004"; subsystemId = "15b3:61b0"; }
              { path = "0000:41:00.3"; id = "15b3:1004"; subsystemId = "15b3:61b0"; }
            ];
          };
        }
      '';
      description = ''
        Declarative Proxmox PCI resource mappings, rendered to
        `/etc/pve/mapping/pci.cfg`. Unlike a hand-edited mapping, the
        `iommugroup` field is resolved from the live kernel on every boot,
        so a re-enumeration that renumbers IOMMU groups does not strand a
        guest with `iommugroup does not match` on `qm start`.
      '';
    };

    pciMappingFailOnMissing = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        When true, `pve-pci-mapping-sync` exits non-zero if any declared PCI
        path is absent or lacks an IOMMU group on this host. Missing entries
        are always omitted from `/etc/pve/mapping/pci.cfg` so the file stays
        syntactically valid.
      '';
    };
  };

  config = lib.mkIf (cfg.enable && mappings != { }) {
    systemd.services.pve-pci-mapping-sync = {
      description = "Render Proxmox PCI mappings with live IOMMU groups";
      wantedBy = [ "multi-user.target" ];
      # pmxcfs must be mounted before /etc/pve is writable; kernel modules
      # and udev must settle so SR-IOV VFs exist before reading /sys.
      after = [
        "pve-cluster.service"
        "systemd-modules-load.service"
        "systemd-udev-settle.service"
      ];
      requires = [ "pve-cluster.service" ];
      before = [ "pve-guests.service" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = lib.getExe syncScript;
      };
    };
  };
}
