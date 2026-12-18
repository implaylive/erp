-- =====================================================================
-- IMPlay × Asaas · envia o endereço do cliente antes de emitir a NF  (ERP v123)
-- A Prefeitura exige endereço completo + CEP do tomador.
-- Lê Clientes › endereço e CEP e atualiza o cliente no Asaas.
-- =====================================================================

create or replace function public.imp_asaas_endereco(p_nome text) returns void
language plpgsql security definer set search_path = public as $$
declare c record; cid text; partes text[]; p text; limpa text[] := '{}'; v_cep text;
        rua text; num text; bairro text; compl text; n int; i int;
begin
  select * into c from public.imp_clientes
   where lower(trim(marca)) = lower(trim(p_nome)) or lower(trim(coalesce(empresa,''))) = lower(trim(p_nome))
   order by (status = 'ativo') desc, (coalesce(imp_clientes.cep,'') <> '') desc,
            (length(regexp_replace(coalesce(cnpj, ''), '\D', '', 'g')) in (11, 14)) desc limit 1;
  if c.id is null then raise exception 'Cliente "%" não encontrado em Clientes.', p_nome; end if;
  v_cep := regexp_replace(coalesce(nullif(c.cep, ''), substring(coalesce(c.endereco, '') from '(\d{2}\.?\d{3}-?\d{3})'), ''), '\D', '', 'g');
  if length(v_cep) <> 8 then
    raise exception 'Falta o CEP de "%": abra Clientes › %, preencha o CEP e tente de novo.', c.marca, c.marca;
  end if;
  if coalesce(trim(c.endereco), '') = '' then
    raise exception 'Falta o endereço de "%": abra Clientes › %, preencha o endereço e tente de novo.', c.marca, c.marca;
  end if;
  -- "Rua X, 123, complemento, Bairro, Cidade/UF, CEP ..."
  partes := string_to_array(c.endereco, ',');
  foreach p in array partes loop
    p := trim(p);
    if p <> '' and p !~* '^cep' then limpa := limpa || p; end if;
  end loop;
  n := coalesce(array_length(limpa, 1), 0);
  rua := limpa[1];
  num := coalesce(nullif(substring(coalesce(limpa[2], '') from '(\d[\d\.]*)'), ''), 'S/N');
  num := replace(num, '.', '');
  if n >= 4 then bairro := limpa[n - 1]; else bairro := coalesce(limpa[3], 'Centro'); end if;
  compl := null;
  if n >= 5 then
    for i in 3 .. n - 2 loop compl := concat_ws(', ', compl, limpa[i]); end loop;
  end if;
  cid := public.imp_asaas_cliente(c.marca);
  perform public.imp_asaas_req('POST', '/customers/' || cid, jsonb_strip_nulls(jsonb_build_object(
    'address', left(rua, 120), 'addressNumber', left(num, 10), 'complement', left(compl, 120),
    'province', left(bairro, 60), 'postalCode', v_cep)));
end $$;
revoke all on function public.imp_asaas_endereco(text) from public, anon, authenticated;

-- emitir NF: atualiza o endereço do cliente no Asaas antes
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

  -- nota anterior com erro: cancela no Asaas antes de criar outra
  if f.nf_id is not null and f.nf_status = 'ERROR' then
    begin perform public.imp_asaas_req('POST', '/invoices/' || f.nf_id || '/cancel'); exception when others then null; end;
  end if;

  perform public.imp_asaas_endereco(f.contraparte);

  -- a Prefeitura de SP só aceita caracteres Latin-1 (sem travessão, aspas curvas, emoji)
  p_desc := regexp_replace(translate(coalesce(nullif(trim(p_desc), ''), f.descricao, 'Servicos de live commerce'),
                                     '–—“”‘’•…', '--""''''-.'), '[^ -ÿ]', ' ', 'g');
  p_desc := trim(regexp_replace(p_desc, '\s+', ' ', 'g'));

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
                                'pis', 0, 'cofins', 0, 'csll', 0, 'inss', 0,
                                -- IRRF retido 1,5% (contabilidade, dez/2026); abaixo de R$ 10 de IR não retém
                                'ir', case when f.valor * 0.015 >= 10 then 1.5 else 0 end,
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
  exception when others then null;
  end;
  return jsonb_build_object('id', inv ->> 'id', 'status', inv ->> 'status', 'numero', inv ->> 'number', 'url', inv ->> 'pdfUrl');
end $$;

-- envia já o endereço dos clientes que estão no Asaas
do $$ declare m text; begin
  for m in select distinct marca from public.imp_clientes where asaas_id is not null loop
    begin perform public.imp_asaas_endereco(m); exception when others then raise notice '%: %', m, sqlerrm; end;
  end loop;
end $$;

select marca, cep, asaas_id is not null as no_asaas from public.imp_clientes where asaas_id is not null order by marca;
