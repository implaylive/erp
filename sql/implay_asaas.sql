-- =====================================================================
-- IMPlay × Asaas  (ERP v118)
-- Gera cobranças (boleto/Pix) no Asaas a partir do Financeiro › A receber
-- e dá baixa automática quando o cliente paga (verifica a cada 30 min).
-- Rode este arquivo inteiro UMA vez no Supabase › SQL Editor.
-- A chave do Asaas NÃO fica aqui: vai no Vault (passo separado).
-- =====================================================================

create extension if not exists http with schema extensions;

alter table public.imp_fin      add column if not exists asaas_id     text;
alter table public.imp_fin      add column if not exists asaas_url    text;
alter table public.imp_fin      add column if not exists asaas_status text;
alter table public.imp_clientes add column if not exists asaas_id     text;

-- quem está chamando é sócio ativo?
create or replace function public.imp_asaas_socio() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.imp_membros
                 where id = public.imp_chk_eu() and papel = 'socio' and status = 'ativo');
$$;

-- chamada à API do Asaas (uso interno; a chave sai do Vault)
create or replace function public.imp_asaas_req(p_method text, p_path text, p_body jsonb default null)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare k text; r extensions.http_response;
begin
  select decrypted_secret into k from vault.decrypted_secrets
   where name = 'asaas_api_key' order by created_at desc limit 1;
  if coalesce(k, '') = '' then
    raise exception 'A chave do Asaas ainda não foi configurada no Supabase.';
  end if;
  select * into r from extensions.http(row(
      p_method::extensions.http_method,
      'https://api.asaas.com/v3' || p_path,
      array[extensions.http_header('access_token', k),
            extensions.http_header('User-Agent', 'IMPlay-ERP/1.0')],
      'application/json',
      case when p_body is not null then p_body::text when upper(p_method) in ('POST','PUT') then '{}' else null end
    )::extensions.http_request);
  if r.status >= 300 then
    raise exception 'Asaas respondeu %: %', r.status, left(coalesce(r.content, ''), 300);
  end if;
  return coalesce(nullif(r.content, ''), '{}')::jsonb;
end $$;

-- acha ou cria o cliente no Asaas (pelo CNPJ/CPF da ficha do cliente)
create or replace function public.imp_asaas_cliente(p_nome text) returns text
language plpgsql security definer set search_path = public as $$
declare c record; doc text; res jsonb; cid text; em text;
begin
  select * into c from public.imp_clientes
   where lower(trim(marca)) = lower(trim(p_nome)) or lower(trim(coalesce(empresa,''))) = lower(trim(p_nome))
   order by (status = 'ativo') desc,
            (length(regexp_replace(coalesce(cnpj, ''), '\D', '', 'g')) in (11, 14)) desc limit 1;
  if c.id is null then
    raise exception 'Cliente "%" não encontrado em Clientes. O nome da cobrança precisa ser igual à marca cadastrada.', p_nome;
  end if;
  if c.asaas_id is not null then return c.asaas_id; end if;
  doc := regexp_replace(coalesce(c.cnpj, ''), '\D', '', 'g');
  if length(doc) not in (11, 14) then
    raise exception 'Cadastre o CNPJ de "%" na ficha do cliente antes de gerar a cobrança.', p_nome;
  end if;
  res := public.imp_asaas_req('GET', '/customers?cpfCnpj=' || doc);
  if jsonb_array_length(coalesce(res -> 'data', '[]'::jsonb)) > 0 then
    cid := res -> 'data' -> 0 ->> 'id';
  else
    em := nullif(trim(coalesce(nullif(c.fin_email, ''), c.contato_email, '')), '');
    if em is not null and em !~ '@' then em := null; end if;
    res := public.imp_asaas_req('POST', '/customers', jsonb_strip_nulls(jsonb_build_object(
             'name', coalesce(nullif(trim(c.empresa), ''), c.marca),
             'cpfCnpj', doc,
             'email', em,
             'externalReference', c.id::text)));
    cid := res ->> 'id';
  end if;
  update public.imp_clientes set asaas_id = cid where id = c.id;
  return cid;
end $$;

-- gera a cobrança de um lançamento "a receber"
create or replace function public.imp_asaas_cobrar(p_fin uuid, p_desc text default null,
                                                   p_tipo text default 'UNDEFINED', p_venc date default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare f record; cid text; res jsonb; venc date;
begin
  if not public.imp_asaas_socio() then raise exception 'Só sócios podem gerar cobranças.'; end if;
  select * into f from public.imp_fin where id = p_fin for update;
  if f.id is null or f.tipo <> 'entrada' then raise exception 'Cobrança não encontrada.'; end if;
  if f.pago_em is not null then raise exception 'Essa cobrança já está marcada como recebida.'; end if;
  if f.asaas_id is not null then
    return jsonb_build_object('id', f.asaas_id, 'url', f.asaas_url, 'status', f.asaas_status, 'ja', true);
  end if;
  cid  := public.imp_asaas_cliente(f.contraparte);
  venc := greatest(coalesce(p_venc, f.vencimento::date, current_date + 3), current_date);
  res  := public.imp_asaas_req('POST', '/payments', jsonb_build_object(
            'customer', cid,
            'billingType', upper(coalesce(nullif(p_tipo, ''), 'UNDEFINED')),
            'value', round(f.valor::numeric, 2),
            'dueDate', to_char(venc, 'YYYY-MM-DD'),
            'description', left(coalesce(nullif(p_desc, ''), f.descricao, 'IMPlay Live Commerce'), 500),
            'externalReference', f.id::text));
  update public.imp_fin
     set asaas_id = res ->> 'id', asaas_url = res ->> 'invoiceUrl', asaas_status = res ->> 'status', vencimento = venc
   where id = f.id;
  return jsonb_build_object('id', res ->> 'id', 'url', res ->> 'invoiceUrl', 'status', res ->> 'status');
end $$;

-- cancela a cobrança no Asaas (o lançamento continua no ERP)
create or replace function public.imp_asaas_cancelar(p_fin uuid) returns void
language plpgsql security definer set search_path = public as $$
declare f record;
begin
  if not public.imp_asaas_socio() then raise exception 'Só sócios podem cancelar cobranças.'; end if;
  select * into f from public.imp_fin where id = p_fin;
  if f.asaas_id is null then return; end if;
  if f.pago_em is not null then raise exception 'Cobrança já recebida: não dá para cancelar.'; end if;
  perform public.imp_asaas_req('DELETE', '/payments/' || f.asaas_id);
  update public.imp_fin set asaas_id = null, asaas_url = null, asaas_status = null where id = f.id;
end $$;

-- confere no Asaas o que já foi pago e dá baixa no ERP
create or replace function public.imp_asaas_sync() returns integer
language plpgsql security definer set search_path = public as $$
declare f record; res jsonb; st text; n int := 0;
begin
  if auth.uid() is not null and not public.imp_asaas_socio() then
    raise exception 'Só sócios podem atualizar pagamentos.';
  end if;
  for f in select id, asaas_id from public.imp_fin
            where asaas_id is not null and pago_em is null and status = 'ativo' loop
    begin
      res := public.imp_asaas_req('GET', '/payments/' || f.asaas_id);
      st  := res ->> 'status';
      update public.imp_fin set asaas_status = st where id = f.id;
      if st in ('RECEIVED', 'CONFIRMED', 'RECEIVED_IN_CASH') then
        update public.imp_fin
           set pago_em = coalesce((res ->> 'paymentDate')::date, (res ->> 'clientPaymentDate')::date, current_date)
         where id = f.id;
        n := n + 1;
      end if;
    exception when others then null;
    end;
  end loop;
  return n;
end $$;

-- teste de conexão (mostra o saldo da conta)
create or replace function public.imp_asaas_teste() returns jsonb
language plpgsql security definer set search_path = public as $$
begin
  if not public.imp_asaas_socio() then raise exception 'Só sócios.'; end if;
  return public.imp_asaas_req('GET', '/finance/balance');
end $$;

revoke all on function public.imp_asaas_req(text, text, jsonb) from public, anon, authenticated;
revoke all on function public.imp_asaas_cliente(text)          from public, anon, authenticated;
revoke all on function public.imp_asaas_cobrar(uuid, text, text, date) from public, anon;
revoke all on function public.imp_asaas_cancelar(uuid)         from public, anon;
revoke all on function public.imp_asaas_sync()                 from public, anon;
revoke all on function public.imp_asaas_teste()                from public, anon;
grant execute on function public.imp_asaas_cobrar(uuid, text, text, date) to authenticated;
grant execute on function public.imp_asaas_cancelar(uuid) to authenticated;
grant execute on function public.imp_asaas_sync()         to authenticated;
grant execute on function public.imp_asaas_teste()        to authenticated;
grant execute on function public.imp_asaas_socio()        to authenticated;

-- verificação automática a cada 30 minutos
select cron.unschedule('implay-asaas-sync') where exists (select 1 from cron.job where jobname = 'implay-asaas-sync');
select cron.schedule('implay-asaas-sync', '*/30 * * * *', $cmd$ select public.imp_asaas_sync(); $cmd$);

select 'Asaas instalado. Agora guarde a chave no Vault (passo 2).' as resultado;
