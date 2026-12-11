"use server";

import { redirect } from "next/navigation";
import { revalidatePath } from "next/cache";
import { z } from "zod";

import { sendPasswordResetLinkEmail } from "@/lib/email";
import { getSiteUrl } from "@/lib/env";
import { gerarTokenDeSenha, hashDoToken, tokenValido } from "@/lib/password-reset-token";
import { requireUser } from "@/lib/queries";
import { createClient } from "@/lib/supabase/server";

export type PasswordResetRequestState = {
  error?: string;
  success?: string;
  /** O link também aparece para o proprietário, para mandar por outro meio se o e-mail falhar. */
  link?: string;
};

/**
 * Configurações › equipe: o proprietário pede para alguém da equipe criar uma
 * senha nova. Gera um link de uso único (24 h) e manda por e-mail (0043).
 */
export async function requestMemberPasswordResetAction(
  userId: string,
): Promise<PasswordResetRequestState> {
  if (!z.string().uuid().safeParse(userId).success) return { error: "Pessoa inválida." };

  const user = await requireUser();
  const supabase = await createClient();
  const token = gerarTokenDeSenha();

  const { data: pessoa, error } = await supabase.rpc("create_password_reset", {
    p_user: userId,
    p_token_hash: hashDoToken(token),
  });
  if (error || !pessoa) {
    if (error?.message.startsWith("Você ")) return { error: error.message };
    return { error: "Não foi possível criar o link. Tente de novo." };
  }

  const link = `${getSiteUrl()}/redefinir-senha/${token}`;
  const { data: eu } = await supabase
    .from("profiles")
    .select("full_name")
    .eq("id", user.id)
    .maybeSingle();

  const envio = await sendPasswordResetLinkEmail({
    to: pessoa.email,
    requesterName: eu?.full_name || "O administrador da equipe",
    link,
  });

  const nome = pessoa.full_name || pessoa.email;
  return envio.sent
    ? { success: `Enviamos para ${pessoa.email} um link para ${nome} criar a senha nova.`, link }
    : {
        error: `O e-mail não pôde ser enviado (${envio.error ?? "motivo desconhecido"}). Copie o link abaixo e mande para ${nome} por outro meio.`,
        link,
      };
}

export type RedeemPasswordState = { error?: string };

const novaSenha = z
  .object({
    token: z.string(),
    password: z
      .string()
      .min(8, "A senha precisa de pelo menos 8 caracteres.")
      .max(72, "A senha pode ter no máximo 72 caracteres."),
    confirm: z.string(),
  })
  .refine((v) => v.password === v.confirm, { message: "As senhas não coincidem." });

/** Página do link: grava a senha nova e já entra com ela. */
export async function redeemPasswordResetAction(
  _prev: RedeemPasswordState,
  formData: FormData,
): Promise<RedeemPasswordState> {
  const parsed = novaSenha.safeParse({
    token: formData.get("token"),
    password: formData.get("password"),
    confirm: formData.get("confirm"),
  });
  if (!parsed.success) return { error: parsed.error.issues[0].message };
  if (!tokenValido(parsed.data.token)) return { error: "Link inválido." };

  const supabase = await createClient();
  const { data: email, error } = await supabase.rpc("redeem_password_reset", {
    p_token_hash: hashDoToken(parsed.data.token),
    p_password: parsed.data.password,
  });
  if (error || !email) {
    if (error?.message.startsWith("Você ")) return { error: error.message };
    return { error: "Não foi possível salvar a senha. Tente de novo." };
  }

  // Se outra pessoa estava logada neste navegador, sai antes de entrar.
  await supabase.auth.signOut();
  const { error: erroLogin } = await supabase.auth.signInWithPassword({
    email,
    password: parsed.data.password,
  });
  if (erroLogin) redirect(`/login?email=${encodeURIComponent(email)}`);

  revalidatePath("/", "layout");
  redirect("/espacos");
}
