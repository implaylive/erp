-- IMPlay · v105 · Entrada automática no Base (Casting e Fornecedores) + Robô do Discord
-- Roda no SQL Editor do Supabase. Pode rodar de novo sem estragar nada.
-- Segurança: nenhuma chave do Supabase sai daqui. O Base recebe só um "ingresso" assinado que vale 2 minutos;
-- o robô recebe uma chave própria que só serve para os comandos de consulta abaixo.
create extension if not exists pgcrypto;

-- 1) Segredos (tabela fechada: ninguém lê pelo app; só no SQL Editor) --------------------------------
create table if not exists public.imp_segredos (nome text primary key, valor text not null, criado_em timestamptz default now());
alter table public.imp_segredos enable row level security;
revoke all on public.imp_segredos from anon, authenticated;
insert into public.imp_segredos(nome, valor) values ('sso_base', encode(gen_random_bytes(32), 'hex')) on conflict (nome) do nothing;
insert into public.imp_segredos(nome, valor) values ('robo_discord', encode(gen_random_bytes(24), 'hex')) on conflict (nome) do nothing;

-- 2) Ingresso para o Base -------------------------------------------------------------------------------
-- Formato: <payload em base64url>.<assinatura HMAC-SHA256 em hex>. Payload: {email,nome,papel,exp,n}
-- Só sócio, básico ou operador ativo recebe ingresso. Vale 120 segundos.
create or replace function public.imp_sso_ticket() returns text
language plpgsql volatile security definer set search_path = public as $$
declare m record; p text; s text;
begin
  select id, nome, email, papel into m from public.imp_membros
   where id = public.imp_chk_eu() and status = 'ativo' and papel in ('socio','basico','operador');
  if not found then raise exception 'sem acesso ao Base'; end if;
  p := jsonb_build_object('email', lower(m.email), 'nome', m.nome, 'papel', m.papel,
         'exp', floor(extract(epoch from now()))::bigint + 120, 'n', encode(gen_random_bytes(9), 'hex'))::text;
  p := translate(replace(encode(convert_to(p, 'utf8'), 'base64'), E'\n', ''), '+/=', '-_');
  select valor into s from public.imp_segredos where nome = 'sso_base';
  return p || '.' || encode(hmac(p, s, 'sha256'), 'hex');
end $$;
revoke all on function public.imp_sso_ticket() from public, anon;
grant execute on function public.imp_sso_ticket() to authenticated;

-- 3) Robô do Discord ------------------------------------------------------------------------------------
alter table public.imp_membros add column if not exists discord text;   -- ID ou @ do Discord de cada pessoa
create table if not exists public.imp_robo_log (
  id bigserial primary key, em timestamptz default now(), discord text, membro_id uuid, comando text, args jsonb, ok boolean, erro text);
alter table public.imp_robo_log enable row level security;
drop policy if exists robo_log_ler on public.imp_robo_log;
create policy robo_log_ler on public.imp_robo_log for select to authenticated
  using (exists (select 1 from public.imp_membros where id = public.imp_chk_eu() and papel = 'socio' and status = 'ativo'));

create or replace function public.imp_robo_hm(t timestamptz) returns text language sql immutable as
$$ select to_char(t at time zone 'America/Sao_Paulo', 'DD/MM HH24:MI') $$;

-- Linha de uma live em texto
create or replace function public.imp_robo_live(j public.imp_jobs) returns jsonb language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'live', 'L-' || lpad(j.numero::text, 4, '0'),
    'marca', coalesce(nullif(j.marca, ''), (select marca from public.imp_clientes where id = j.cliente_id)),
    'quando', public.imp_robo_hm(j.inicio::timestamptz) || '–' || to_char(j.fim::timestamptz at time zone 'America/Sao_Paulo', 'HH24:MI'),
    'plataforma', j.plataforma, 'status', j.status,
    'seller', (select nome from public.imp_membros where id = j.principal_id),
    'reserva', (select nome from public.imp_membros where id = j.substituto_id),
    'operador', (select nome from public.imp_membros where id = j.operador_id))
$$;

-- Comandos (todos só de consulta):
--   quem_sou                         → quem o ERP acha que você é
--   lives      {"dia":"hoje"|"amanha"|"AAAA-MM-DD"}
--   live       {"numero":160}
--   pendencias                       → próximos 7 dias sem seller ou sem operador + lives sem fechamento
--   escala     {"nome":"Luana"}      → próximos 7 dias de uma pessoa
create or replace function public.imp_robo(p_chave text, p_discord text, p_cmd text, p_args jsonb default '{}'::jsonb) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare k text; m record; r jsonb; d date; a jsonb := coalesce(p_args, '{}'::jsonb); quem text := lower(trim(coalesce(p_discord, '')));
begin
  select valor into k from public.imp_segredos where nome = 'robo_discord';
  if k is null or p_chave is distinct from k then raise exception 'chave do robô inválida'; end if;
  select id, nome, papel into m from public.imp_membros
   where status = 'ativo' and papel in ('socio','basico','operador') and quem <> '' and lower(trim(discord)) = quem limit 1;
  if not found then
    insert into public.imp_robo_log(discord, comando, args, ok, erro) values (p_discord, p_cmd, a, false, 'pessoa não cadastrada');
    return jsonb_build_object('ok', false, 'erro', 'Seu Discord não está ligado a ninguém no ERP. Peça a um sócio para cadastrar em Equipe › Robô.');
  end if;
  begin
    case p_cmd
      when 'quem_sou' then r := jsonb_build_object('nome', m.nome, 'papel', m.papel);
      when 'lives' then
        d := case coalesce(a->>'dia', 'hoje') when 'hoje' then (now() at time zone 'America/Sao_Paulo')::date
                                               when 'amanha' then (now() at time zone 'America/Sao_Paulo')::date + 1
                                               else (a->>'dia')::date end;
        select coalesce(jsonb_agg(public.imp_robo_live(j) order by j.inicio), '[]'::jsonb) into r from public.imp_jobs j
         where (j.inicio::timestamptz at time zone 'America/Sao_Paulo')::date = d and j.status <> 'cancelado';
      when 'live' then
        select public.imp_robo_live(j) into r from public.imp_jobs j where j.numero = (a->>'numero')::int;
        if r is null then raise exception 'live não encontrada'; end if;
      when 'pendencias' then
        r := jsonb_build_object(
          'sem_seller', (select coalesce(jsonb_agg(public.imp_robo_live(j) order by j.inicio), '[]'::jsonb) from public.imp_jobs j
             where j.inicio::timestamptz between now() and now() + interval '7 days' and j.status <> 'cancelado' and j.principal_id is null and j.modalidade is distinct from 'aluguel'),
          'sem_operador', (select coalesce(jsonb_agg(public.imp_robo_live(j) order by j.inicio), '[]'::jsonb) from public.imp_jobs j
             where j.inicio::timestamptz between now() and now() + interval '2 days' and j.status <> 'cancelado' and j.operador_id is null and j.modalidade is distinct from 'aluguel'),
          'sem_fechamento', (select coalesce(jsonb_agg(public.imp_robo_live(j) order by j.inicio), '[]'::jsonb) from public.imp_jobs j
             where j.fim::timestamptz <= now() and j.inicio::timestamptz >= '2026-12-01 00:00-03' and j.status <> 'cancelado' and j.fechado_em is null and j.modalidade is distinct from 'aluguel'));
      when 'escala' then
        select coalesce(jsonb_agg(public.imp_robo_live(j) order by j.inicio), '[]'::jsonb) into r from public.imp_jobs j
         where j.inicio::timestamptz between now() - interval '3 hours' and now() + interval '7 days' and j.status <> 'cancelado'
           and exists (select 1 from public.imp_membros x where x.nome ilike '%' || coalesce(a->>'nome', '¬') || '%'
                        and x.id in (j.principal_id, j.substituto_id, j.operador_id));
      else raise exception 'comando desconhecido. Use: quem_sou, lives, live, pendencias, escala';
    end case;
    insert into public.imp_robo_log(discord, membro_id, comando, args, ok) values (p_discord, m.id, p_cmd, a, true);
    return jsonb_build_object('ok', true, 'pedido_por', m.nome, 'resultado', r);
  exception when others then
    insert into public.imp_robo_log(discord, membro_id, comando, args, ok, erro) values (p_discord, m.id, p_cmd, a, false, sqlerrm);
    return jsonb_build_object('ok', false, 'pedido_por', m.nome, 'erro', sqlerrm);
  end;
end $$;
revoke all on function public.imp_robo(text, text, text, jsonb) from public;
grant execute on function public.imp_robo(text, text, text, jsonb) to anon, authenticated;
revoke all on function public.imp_robo_live(public.imp_jobs) from public, anon, authenticated;

select 'ok' as resultado;
