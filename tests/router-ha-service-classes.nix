# Eval checks for services.router-ha.serviceClasses (router-avh):
#   - Every singleActiveUnits entry has a matching single-active class.
#   - Misclassifying a singleActiveUnits entry fails eval.
#   - Omitting preferredNode on a preferred-node-only service fails eval.
#   - /etc/router-ha/pair.json exports gateway-ha, single-active, and preferred-node-only classes.
{
  self,
  lib,
  eval,
}:
let
  baseHa = {
    services.router-ha = {
      enable = true;
      role = "master";
      virtualIp = "10.0.10.1/24";
      vrrpInterface = "eth2";
      vrrpPasswordFile = "/run/secrets/vrrp";
      singleActiveUnits = [ "inadyn.service" "custom-ddns" ];
      serviceClasses.pangolin = {
        haClass = "preferred-node-only";
        unit = "pangolin.service";
        preferredNode = "router1";
        description = "Pangolin/gerbil DB and WireGuard key on router1";
      };
    };
  };
in
{
  router-ha-service-classes-eval = eval.mkNixosEvalCheck "router-ha-service-classes" [
    self.nixosModules.router-ha
    baseHa
    ({ config, ... }:
      let
        sc = config.services.router-ha.serviceClasses;
        pairJson = builtins.fromJSON config.environment.etc."router-ha/pair.json".text;
      in
      {
        assertions = [
          {
            assertion = (sc.keepalived.haClass or null) == "gateway-ha";
            message = "keepalived must be classified as gateway-ha.";
          }
          {
            assertion = (sc.inadyn.haClass or null) == "single-active" && (sc.inadyn.unit or null) == "inadyn.service";
            message = "inadyn.service in singleActiveUnits must be classified as single-active.";
          }
          {
            assertion = (sc.custom-ddns.haClass or null) == "single-active" && (sc.custom-ddns.unit or null) == "custom-ddns.service";
            message = "custom-ddns in singleActiveUnits must be normalized and classified as single-active.";
          }
          {
            assertion = (sc.pangolin.haClass or null) == "preferred-node-only" && (sc.pangolin.preferredNode or null) == "router1";
            message = "pangolin must be classified as preferred-node-only on router1.";
          }
          {
            assertion =
              (pairJson.service_classes.keepalived.ha_class or null) == "gateway-ha"
              && (pairJson.service_classes.inadyn.ha_class or null) == "single-active"
              && (pairJson.service_classes.pangolin.ha_class or null) == "preferred-node-only"
              && (pairJson.service_classes.pangolin.preferred_node or null) == "router1";
            message = "/etc/router-ha/pair.json must export all classified services.";
          }
        ];
      })
  ];

  router-ha-service-classes-misclassified-single-active-fails-eval =
    eval.mkNixosEvalFailureCheck "router-ha-service-classes-misclassified" [
      self.nixosModules.router-ha
      baseHa
      {
        services.router-ha.serviceClasses.inadyn.haClass = lib.mkForce "gateway-ha";
      }
    ];

  router-ha-service-classes-missing-preferred-node-fails-eval =
    eval.mkNixosEvalFailureCheck "router-ha-service-classes-missing-preferred-node" [
      self.nixosModules.router-ha
      {
        services.router-ha = {
          enable = true;
          role = "master";
          virtualIp = "10.0.10.1/24";
          vrrpInterface = "eth2";
          vrrpPasswordFile = "/run/secrets/vrrp";
          serviceClasses.gerbil = {
            haClass = "preferred-node-only";
          };
        };
      }
    ];
}
