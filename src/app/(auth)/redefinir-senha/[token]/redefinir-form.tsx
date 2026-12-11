"use client";

import { useActionState } from "react";

import { redeemPasswordResetAction, type RedeemPasswordState } from "@/app/actions/password-reset";
import { Field, FormError, Input, SubmitButton } from "@/components/ui";

export function RedefinirForm({ token, nome, email }: { token: string; nome: string; email: string }) {
  const [state, formAction] = useActionState<RedeemPasswordState, FormData>(
    redeemPasswordResetAction,
    {},
  );

  return (
    <>
      <div className="mb-8">
        <h1 className="text-2xl font-semibold tracking-tight text-ink-900">Criar nova senha</h1>
        <p className="mt-2 text-sm text-ink-500">
          Olá, {nome}. Escolha a senha nova da conta <strong>{email}</strong> — você já entra em
          seguida.
        </p>
      </div>

      <form action={formAction} className="space-y-5">
        <FormError>{state.error}</FormError>
        <input type="hidden" name="token" value={token} />
        {/* Ajuda o gerenciador de senhas do navegador a salvar para o e-mail certo. */}
        <input type="email" name="username" value={email} autoComplete="username" readOnly hidden />

        <Field label="Nova senha" htmlFor="password" hint="Mínimo de 8 caracteres.">
          <Input
            id="password"
            name="password"
            type="password"
            autoComplete="new-password"
            minLength={8}
            maxLength={72}
            required
          />
        </Field>

        <Field label="Confirmar senha" htmlFor="confirm">
          <Input
            id="confirm"
            name="confirm"
            type="password"
            autoComplete="new-password"
            minLength={8}
            maxLength={72}
            required
          />
        </Field>

        <SubmitButton size="lg" className="w-full">
          Salvar senha e entrar
        </SubmitButton>
      </form>
    </>
  );
}
