import { readFileSync } from "node:fs";
import { installVaultChildGateway, type VaultChildGatewayConfig } from "./gateway.js";

const configPath = process.env.OPPI_VAULT_CHILD_CONFIG;
if (configPath) {
  const config = JSON.parse(readFileSync(configPath, "utf8")) as VaultChildGatewayConfig;
  installVaultChildGateway(config);
}
