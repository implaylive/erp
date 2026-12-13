-- =====================================================================
-- IMPlay × Asaas · Nota fiscal de serviço (NFS-e São Paulo)  (ERP v122)
-- Emite a NF de um lançamento "a receber" pelo Asaas, acompanha o status
-- (agendada → emitida) e guarda número e PDF no ERP.
-- Requer implay_asaas.sql já instalado. Rode este arquivo inteiro UMA vez
-- no Supabase › SQL Editor.
-- Serviço padrão: 02496 | 17.06 (propaganda e publicidade, inclusive
-- promoção de vendas) · ISS 5% · PIS 0,65% · COFINS 3% · sem retenções.
-- =====================================================================

alter table public.imp_fin add column if not exists nf_id     text;
alter table public.imp_fin add column if not exists nf_status text;
alter table public.imp_fin add column if not exists nf_numero text;
alter table public.imp_fin add column if not exists nf_url    text;
alter table public.imp_fin add column if not exists nf_erro   text;

-- atualiza no ERP o que o Asaas diz da nota
create or replace function public.imp_asaas_nf_grava(p_fin uuid, inv jsonb) returns void
language sql security definer set search_path = public as $$
  update public.imp_fin
     set nf_id     = coalesce(inv ->> 'id', nf_id),
         nf_status = inv ->> 'status',
         nf_numero = coalesce(nullif(inv ->> 'number', ''), nf_numero),
         nf_url    = coalesce(nullif(inv ->> 'pdfUrl', ''), nf_url),
         nf_erro   = case when inv ->> 'status' = 'ERROR' then left(coalesce(inv ->> 'statusDescription', ''), 300) else null end
   where id = p_fin;
$$;

-- emite a nota fiscal de um lançamento
create or replace function public.imp_asaas_nf(p_fin uuid, p_desc text default null, p_obs text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare f record; cid text; svc jsonb; body jsonb; inv jsonb;
begin
  if not public.imp_asaas_socio() then raise exception 'Só sócios podem emitir nota fiscal.'; end if;
  select * into f from public.imp_fin where id = p_fin for update;
  if f.id is null or f.tipo <> 'entrada' then raise exception 'Lançamento não encontrado.'; end if;
  if f.nf_id is not null and coalesce(f.nf_status, '') not in ('CANCELED', 'ERROR') then
    raise exception 'Esse lançamento já tem nota fiscal (%).', coalesce(f.nf_status, 'agendada');
  end if;
  if coalesce(f.valor, 0) <= 0 then raise exception 'Valor inválido para nota fiscal.'; end if;

  -- serviço municipal cadastrado no Asaas (02496)
  begin
    select x into svc from jsonb_array_elements(
             public.imp_asaas_req('GET', '/fiscalInfo/services?description=02496&limit=20') -> 'data') x
     where x ->> 'description' like '%17.06 - Propaganda%' limit 1;
  exception when others then svc := null;
  end;

  body := jsonb_build_object(
    'serviceDescription', left(coalesce(nullif(trim(p_desc), ''), f.descricao, 'Serviços de live commerce'), 2000),
    'observations',       left(coalesce(nullif(trim(p_obs), ''), 'IMPlay Live Commerce'), 1000),
    'externalReference',  f.id::text,
    'value',              round(f.valor::numeric, 2),
    'deductions',         0,
    'effectiveDate',      to_char(current_date, 'YYYY-MM-DD'),
    'taxes', jsonb_build_object('retainIss', false, 'iss', 5,
                                'pisCofinsTaxStatus', 'STANDARD_TAXABLE_OPERATION',
                                'operationPis', 0.65, 'operationCofins', 3,
                                'pis', 0, 'cofins', 0, 'csll', 0, 'inss', 0, 'ir', 0,
                                -- IBS/CBS (reforma tributária) — conforme nota-modelo da contabilidade
                                'nbsCode', '1.1406.19.00', 'taxSituationCode', '000',
                                'taxClassificationCode', '000001', 'operationIndicatorCode', '100301'));
  if svc is not null and svc ->> 'id' is not null then
    body := body || jsonb_build_object('municipalServiceId', svc ->> 'id',
                                       'municipalServiceName', coalesce(svc ->> 'description', 'Propaganda e publicidade'));
  else
    body := body || jsonb_build_object('municipalServiceCode', '02496',
                                       'municipalServiceName', 'Propaganda e publicidade, inclusive promoção de vendas');
  end if;

  if f.asaas_id is not null then
    body := body || jsonb_build_object('payment', f.asaas_id);
  else
    cid  := public.imp_asaas_cliente(f.contraparte);
    body := body || jsonb_build_object('customer', cid);
  end if;

  inv := public.imp_asaas_req('POST', '/invoices', body);
  perform public.imp_asaas_nf_grava(f.id, inv);
  begin
    inv := public.imp_asaas_req('POST', '/invoices/' || (inv ->> 'id') || '/authorize');
    perform public.imp_asaas_nf_grava(f.id, inv);
  exception when others then null;   -- fica agendada para hoje; o Asaas emite sozinho
  end;
  return jsonb_build_object('id', inv ->> 'id', 'status', inv ->> 'status', 'numero', inv ->> 'number', 'url', inv ->> 'pdfUrl');
end $$;

-- confere no Asaas as notas em andamento
create or replace function public.imp_asaas_nf_sync() returns integer
language plpgsql security definer set search_path = public as $$
declare f record; inv jsonb; n int := 0;
begin
  if auth.uid() is not null and not public.imp_asaas_socio() then raise exception 'Só sócios.'; end if;
  for f in select id, nf_id from public.imp_fin
            where nf_id is not null and coalesce(nf_status, '') not in ('AUTHORIZED', 'CANCELED') loop
    begin
      inv := public.imp_asaas_req('GET', '/invoices/' || f.nf_id);
      perform public.imp_asaas_nf_grava(f.id, inv);
      if inv ->> 'status' = 'AUTHORIZED' then n := n + 1; end if;
    exception when others then null;
    end;
  end loop;
  return n;
end $$;

-- cancela a nota fiscal
create or replace function public.imp_asaas_nf_cancelar(p_fin uuid) returns void
language plpgsql security definer set search_path = public as $$
declare f record; inv jsonb;
begin
  if not public.imp_asaas_socio() then raise exception 'Só sócios podem cancelar nota fiscal.'; end if;
  select * into f from public.imp_fin where id = p_fin;
  if f.nf_id is null then return; end if;
  inv := public.imp_asaas_req('POST', '/invoices/' || f.nf_id || '/cancel');
  perform public.imp_asaas_nf_grava(f.id, inv);
end $$;

revoke all on function public.imp_asaas_nf_grava(uuid, jsonb)    from public, anon, authenticated;
revoke all on function public.imp_asaas_nf(uuid, text, text)     from public, anon;
revoke all on function public.imp_asaas_nf_sync()                from public, anon;
revoke all on function public.imp_asaas_nf_cancelar(uuid)        from public, anon;
grant execute on function public.imp_asaas_nf(uuid, text, text)  to authenticated;
grant execute on function public.imp_asaas_nf_sync()             to authenticated;
grant execute on function public.imp_asaas_nf_cancelar(uuid)     to authenticated;

select cron.unschedule('implay-asaas-nf') where exists (select 1 from cron.job where jobname = 'implay-asaas-nf');
select cron.schedule('implay-asaas-nf', '*/15 * * * *', $cmd$ select public.imp_asaas_nf_sync(); $cmd$);

select 'Nota fiscal pelo Asaas instalada.' as resultado;
