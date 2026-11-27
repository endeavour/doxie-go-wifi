{
  description = "Configure a Doxie Go Wi-Fi scanner from Linux";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-25.05";

  outputs = { self, nixpkgs }:
    let
      systems = [ "x86_64-linux" "aarch64-linux" ];
      forAll = f: nixpkgs.lib.genAttrs systems (system: f (import nixpkgs { inherit system; }));
    in
    {
      packages = forAll (pkgs: {
        default = pkgs.writeShellApplication {
          name = "doxie-wifi";
          runtimeInputs = [
            pkgs.curl
            pkgs.jq
            pkgs.usbutils
            pkgs.networkmanager
            pkgs.python3
          ];
          text = builtins.readFile ./doxie-wifi.sh;
        };
      });

      apps = forAll (pkgs: {
        default = {
          type = "app";
          program = "${self.packages.${pkgs.system}.default}/bin/doxie-wifi";
        };
      });

      devShells = forAll (pkgs: {
        default = pkgs.mkShell {
          packages = [
            pkgs.curl
            pkgs.jq
            pkgs.usbutils
            pkgs.networkmanager
            pkgs.python3
          ];
        };
      });
    };
}
