-- =============================================================================
-- 0043 — Proprietário pede para alguém da equipe redefinir a senha
-- =============================================================================
-- Em Configurações › Convidados e funções, o proprietário clica em
-- "Redefinir senha" numa pessoa da equipe. O site cria um link de uso único
-- (vale 24 h) e manda por e-mail para ela; a pessoa abre o link, escolhe a
-- senha nova e já entra.
--
-- O token do link nunca fica no banco: o site guarda só o SHA-256 dele, e
-- só quem tem o link consegue usar. Sem depender do e-mail do Supabase Auth
-- (o e-mail sai pelo Resend do site).
--
-- É seguro rodar de novo.

create extension if not exists pgcrypto with schema extensions;

create table if not exists public.password_reset_links (
  id           uuid primary key default gen_random_uuid(),
  user_id      uuid not null references public.profiles (id) on delete cascade,
  requested_by uuid not null references public.profiles (id) on delete cascade,
  token_hash   text not null unique,
  created_at   timestamptz not null default now(),
  expires_at   timestamptz not null default now() + interval '24 hours',
  used_at      timestamptz
);

create index if not exists password_reset_links_user_idx on public.password_reset_links (user_id);

-- Ninguém lê nem escreve direto: só pelas funções abaixo.
alter table public.password_reset_links enable row level security;

-- -----------------------------------------------------------------------------
-- 1. Proprietário cria o link para alguém da equipe dele
-- -----------------------------------------------------------------------------
create or replace function public.create_password_reset(p_user uuid, p_token_hash text)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  eu uuid := auth.uid();
  pessoa record;
begin
  if eu is null then
    raise exception 'Você precisa estar logado.' using errcode = '42501';
  end if;
  if p_user = eu then
    raise exception 'Você não pode redefinir a sua própria senha por aqui — use Alterar senha.' using errcode = '42501';
  end if;
  if not exists (select 1 from public.team_members t where t.owner_id = eu and t.user_id = p_user) then
    raise exception 'Você só pode redefinir a senha de quem é da sua equipe.' using errcode = '42501';
  end if;
  if p_token_hash !~ '^[0-9a-f]{64}$' then
    raise exception 'Link inválido.' using errcode = '22023';
  end if;

  select p.email, p.full_name into pessoa from public.profiles p where p.id = p_user;

  -- Um link valendo por vez: o novo substitui os anteriores.
  delete from public.password_reset_links where user_id = p_user and used_at is null;

  insert into public.password_reset_links (user_id, requested_by, token_hash)
  values (p_user, eu, p_token_hash);

  return jsonb_build_object('email', pessoa.email, 'full_name', pessoa.full_name);
end;
$$;

revoke execute on function public.create_password_reset(uuid, text) from anon, public;
grant execute on function public.create_password_reset(uuid, text) to authenticated;

-- -----------------------------------------------------------------------------
-- 2. Página do link: para quem é (sem login)
-- -----------------------------------------------------------------------------
create or replace function public.password_reset_info(p_token_hash text)
returns jsonb
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select jsonb_build_object('email', p.email, 'full_name', p.full_name)
  from public.password_reset_links l
  join public.profiles p on p.id = l.user_id
  where l.token_hash = p_token_hash
    and l.used_at is null
    and l.expires_at > now();
$$;

revoke execute on function public.password_reset_info(text) from public;
grant execute on function public.password_reset_info(text) to anon, authenticated;

-- -----------------------------------------------------------------------------
-- 3. A pessoa escolhe a senha nova (sem login; o link é a prova)
-- -----------------------------------------------------------------------------
-- Grava a senha no formato do Supabase Auth (bcrypt). Devolve o e-mail, para
-- o site já fazer o login com a senha nova.
create or replace function public.redeem_password_reset(p_token_hash text, p_password text)
returns text
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  link public.password_reset_links;
  email_da_conta text;
begin
  if p_password is null or length(p_password) < 8 then
    raise exception 'Você precisa usar uma senha com pelo menos 8 caracteres.' using errcode = '22023';
  end if;
  if octet_length(p_password) > 72 then
    raise exception 'Você pode usar no máximo 72 caracteres na senha.' using errcode = '22023';
  end if;

  select * into link
  from public.password_reset_links l
  where l.token_hash = p_token_hash and l.used_at is null and l.expires_at > now()
  for update;

  if not found then
    raise exception 'Você abriu um link que já foi usado ou expirou. Peça um novo a quem administra a equipe.' using errcode = '22023';
  end if;

  update auth.users u
  set encrypted_password = extensions.crypt(p_password, extensions.gen_salt('bf', 10)),
      email_confirmed_at = coalesce(u.email_confirmed_at, now()),
      updated_at = now()
  where u.id = link.user_id
  returning u.email into email_da_conta;

  if email_da_conta is null then
    raise exception 'Você abriu um link de uma conta que não existe mais.' using errcode = '22023';
  end if;

  update public.password_reset_links set used_at = now() where id = link.id;
  return email_da_conta;
end;
$$;

revoke execute on function public.redeem_password_reset(text, text) from public;
grant execute on function public.redeem_password_reset(text, text) to anon, authenticated;

-- Aviso (não bloqueia): o dono das funções precisa poder gravar em auth.users.
do $$
begin
  if not has_table_privilege(current_user, 'auth.users', 'UPDATE') then
    raise warning 'O papel % não pode alterar auth.users; "Redefinir senha" vai falhar.', current_user;
  end if;
end $$;
