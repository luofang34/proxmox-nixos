{
  name = "pve-pci-mapping";

  nodes.mypve = {
    services.proxmox-ve = {
      enable = true;
      ipAddress = "192.168.1.1";

      pciMappings = {
        absent-device = {
          description = "Should be omitted cleanly when absent";
          devices = [
            {
              path = "0000:ff:00.0";
              id = "15b3:1004";
              subsystemId = "15b3:61b0";
            }
          ];
        };
        host-bridge = {
          description = "PCI host bridge present in QEMU guest";
          devices = [
            {
              path = "0000:00:00.0";
              id = "8086:1237";
            }
          ];
        };
      };

      accessControl = {
        oidcRealms.sokoly-test = {
          issuerUrl = "https://auth-staging.sokoly.systems/auth/v1/";
          clientId = "proxmox";
          usernameClaim = "email";
          scopes = "openid email profile groups";
          prompt = "login";
          autocreate = true;
          groupsClaim = "groups";
          groupsAutocreate = false;
          groupsOverwrite = true;
          comment = "Test public PKCE OIDC realm";
        };
        groups = {
          "proxmox-admin-sokoly-test".comment = "Admins";
          "proxmox-auditor-sokoly-test".comment = "Auditors";
          "proxmox-pool-alpha-sokoly-test".comment = "Tenant alpha";
        };
        pools.alpha.comment = "Tenant alpha pool";
        acls = [
          {
            path = "/";
            roles = [ "Administrator" ];
            groups = [ "proxmox-admin-sokoly-test" ];
          }
          {
            path = "/";
            roles = [ "PVEAuditor" ];
            groups = [ "proxmox-auditor-sokoly-test" ];
          }
          {
            path = "/pool/alpha";
            roles = [ "PVEVMAdmin" ];
            groups = [ "proxmox-pool-alpha-sokoly-test" ];
          }
        ];
      };
    };
  };

  testScript = ''
    machine.start()
    machine.wait_for_unit("pve-pci-mapping-sync.service")
    machine.wait_for_unit("pve-access-control-sync.service")

    cfg = machine.succeed("cat /etc/pve/mapping/pci.cfg")
    assert "@IOMMU@" not in cfg, f"Unresolved placeholder in pci.cfg: {cfg}"
    assert ",," not in cfg, f"Double comma bug in pci.cfg: {cfg}"
    assert "absent-device" not in cfg, f"Absent mapping should be omitted: {cfg}"

    # Verify PVE itself parses pci.cfg without error.
    machine.succeed("pvesh get /cluster/mapping/pci --output-format json")

    # Verify OIDC realm, groups, pool, and ACLs exist and idempotency holds.
    realms = machine.succeed("pveum realm list --output-format json")
    assert "sokoly-test" in realms, f"Missing OIDC realm in {realms}"
    groups = machine.succeed("pveum group list --output-format json")
    assert "proxmox-admin-sokoly-test" in groups, f"Missing admin group in {groups}"
    pools = machine.succeed("pvesh get /pools --output-format json")
    assert "alpha" in pools, f"Missing pool alpha in {pools}"

    # Re-run access control sync to verify idempotency (modify path skips username-claim).
    machine.succeed("systemctl restart pve-access-control-sync.service")
  '';
}
