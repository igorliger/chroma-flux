import type { Metadata } from "next";
import Link from "next/link";

import { hashDoToken, tokenValido } from "@/lib/password-reset-token";
import { createClient } from "@/lib/supabase/server";

import { RedefinirForm } from "./redefinir-form";

export const metadata: Metadata = { title: "Criar nova senha" };

/** Link do e-mail "Crie uma nova senha" (pedido pelo proprietário da equipe, 0043). */
export default async function RedefinirSenhaPage({
  params,
}: {
  params: Promise<{ token: string }>;
}) {
  const { token } = await params;
  let pessoa: { email: string; full_name: string | null } | null = null;
  if (tokenValido(token)) {
    const supabase = await createClient();
    const { data } = await supabase.rpc("password_reset_info", { p_token_hash: hashDoToken(token) });
    pessoa = data ?? null;
  }

  if (!pessoa) {
    return (
      <>
        <h1 className="text-2xl font-semibold tracking-tight text-ink-900">Link expirado</h1>
        <p className="mt-2 text-sm text-ink-500">
          Este link já foi usado ou passou de 24 horas. Peça um novo a quem administra a equipe.
        </p>
        <p className="mt-6 text-sm">
          <Link href="/login" className="font-medium text-brand-600 hover:text-brand-700">
            Ir para o login
          </Link>
        </p>
      </>
    );
  }

  return <RedefinirForm token={token} nome={pessoa.full_name || pessoa.email} email={pessoa.email} />;
}
