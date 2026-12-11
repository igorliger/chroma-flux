// Só para uso no servidor (Server Actions): depende de node:crypto.
import { createHash, randomBytes } from "node:crypto";

/** Token do link "Redefinir senha" (0043): 32 bytes aleatórios, em base64url. */
export function gerarTokenDeSenha(): string {
  return randomBytes(32).toString("base64url");
}

/** O banco guarda só o SHA-256 do token, em hexadecimal. */
export function hashDoToken(token: string): string {
  return createHash("sha256").update(token).digest("hex");
}

export function tokenValido(token: unknown): token is string {
  return typeof token === "string" && /^[A-Za-z0-9_-]{43}$/.test(token);
}
