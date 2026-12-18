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

