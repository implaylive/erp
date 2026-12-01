-- IMPlay · v102 · Fechamento diário das lives
-- Roda no SQL Editor do Supabase. Pode rodar de novo sem estragar nada. Precisa do implay_checklist_prelive.sql (já rodado).
-- Não cria tabela nova: o fechamento fica na própria live (imp_jobs), em 3 colunas novas.

-- 1) Colunas novas na live -------------------------------------------------------------------
alter table public.imp_jobs add column if not exists fechamento jsonb;          -- o que aconteceu de verdade (ver formato abaixo)
alter table public.imp_jobs add column if not exists fechado_em timestamptz;    -- quando foi fechada
alter table public.imp_jobs add column if not exists fechado_por uuid;          -- membro (imp_membros.id) que fechou
-- formato de fechamento:
-- {realizada:bool, motivo, inicio, fim, horas, ocorrencias, por_nome,
--  sellers:[{id, nome, escalada:bool, status:'presente'|'atraso'|'saiu_cedo'|'faltou'|'substituta', entrada, saida, horas, obs}]}

-- 2) Lives que o operador precisa fechar (coordenação vê todas) ------------------------------
-- Pendente = já terminou, não foi cancelada antes e ainda não tem fechamento. Janela: últimos p_dias.
create or replace function public.imp_fech_pendentes(p_dias int default 14) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare eu jsonb := public.imp_op_entrar(); coord boolean; r jsonb := '[]'::jsonb; j record; sel jsonb;
begin
  if eu is null then raise exception 'sem acesso'; end if;
  coord := (eu->>'coord')::boolean;
  for j in
    select * from public.imp_jobs
     where fim::timestamptz <= now()
       and inicio::timestamptz >= now() - make_interval(days => greatest(1, least(p_dias, 60)))
       and status <> 'cancelado' and fechado_em is null
       and modalidade is distinct from 'aluguel'
       and (coord or operador_id = public.imp_chk_eu())
     order by inicio
  loop
    r := r || jsonb_build_object(
      'id', j.id, 'numero', j.numero, 'inicio', j.inicio, 'fim', j.fim, 'plataforma', j.plataforma,
      'marca', coalesce(nullif(j.marca,''), (select marca from public.imp_clientes where id = j.cliente_id)),
      'operador_id', j.operador_id, 'operador', (select nome from public.imp_membros where id = j.operador_id),
      'meu', j.operador_id = public.imp_chk_eu(),
      'escala', coalesce((select jsonb_agg(jsonb_build_object('id', m.id, 'nome', m.nome)) from public.imp_membros m
                   where m.id = j.principal_id or m.id::text in (select jsonb_array_elements_text(coalesce(to_jsonb(j.clt_ids), '[]'::jsonb)))), '[]'::jsonb),
      'substituto', (select jsonb_build_object('id', m.id, 'nome', m.nome) from public.imp_membros m where m.id = j.substituto_id));
  end loop;
  select coalesce(jsonb_agg(jsonb_build_object('id', id, 'nome', nome) order by nome), '[]'::jsonb) into sel
    from public.imp_membros where status = 'ativo' and (papel = 'seller' or vinculo = 'clt');
  return jsonb_build_object('lives', r, 'sellers', sel);
end $$;

-- 3) Salvar o fechamento -----------------------------------------------------------------------
-- Quem pode: o operador da live ou a coordenação. A coordenação pode corrigir um fechamento já feito.
create or replace function public.imp_fech_salvar(p_job text, p_dados jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare eu jsonb := public.imp_op_entrar(); j public.imp_jobs; d jsonb; real boolean;
begin
  if eu is null then raise exception 'sem acesso'; end if;
  select * into j from public.imp_jobs where id::text = p_job;
  if not found then raise exception 'live não encontrada'; end if;
  if not ((eu->>'coord')::boolean or j.operador_id = public.imp_chk_eu()) then raise exception 'só o operador da live ou a coordenação'; end if;
  if j.fechado_em is not null and not (eu->>'coord')::boolean then raise exception 'esta live já foi fechada; peça à coordenação para corrigir'; end if;
  if p_dados ? 'realizada' is false then raise exception 'diga se a live aconteceu'; end if;
  real := (p_dados->>'realizada')::boolean;
  if not real and coalesce(trim(p_dados->>'motivo'), '') = '' then raise exception 'conte por que a live não aconteceu'; end if;
  if real and (p_dados->>'inicio' is null or p_dados->>'fim' is null) then raise exception 'falta o horário real'; end if;
  d := p_dados || jsonb_build_object('por', eu->>'id', 'por_nome', eu->>'nome', 'em', now());
  update public.imp_jobs set
    fechamento = d, fechado_em = now(), fechado_por = (eu->>'id')::uuid,
    inicio_real = case when real then (p_dados->>'inicio')::timestamptz else inicio_real end,
    fim_real    = case when real then (p_dados->>'fim')::timestamptz else fim_real end,
    status      = case when real then 'realizado' else 'cancelado' end
  where id = j.id;
  return d;
end $$;

-- 4) Reabrir (só coordenação) --------------------------------------------------------------------
create or replace function public.imp_fech_reabrir(p_job text) returns void
language plpgsql security definer set search_path = public as $$
declare eu jsonb := public.imp_op_entrar();
begin
  if eu is null or not (eu->>'coord')::boolean then raise exception 'só a coordenação'; end if;
  update public.imp_jobs set fechado_em = null, fechado_por = null, status = 'aberto' where id::text = p_job;
end $$;

revoke all on function public.imp_fech_pendentes(int), public.imp_fech_salvar(text, jsonb), public.imp_fech_reabrir(text) from public, anon;
grant execute on function public.imp_fech_pendentes(int), public.imp_fech_salvar(text, jsonb), public.imp_fech_reabrir(text) to authenticated;

select 'ok' as resultado;
