-- IMPlay · v107 · Acesso provisório de seller (7 dias para mandar documento + selfie)
-- Roda no SQL Editor do Supabase. Pode rodar de novo sem estragar nada.
-- O que muda: a regra "só ativa seller com identidade aprovada" continua valendo,
-- EXCETO quando um sócio libera acesso provisório (até 7 dias a partir de hoje).

alter table public.imp_membros add column if not exists provisorio_ate date;

-- Ajusta a regra existente do banco (a que mostra "Para ativar um seller, confira e aprove a identidade...")
do $$
declare f record; d text; d2 text; n int := 0;
begin
  for f in
    select p.oid, p.proname from pg_proc p join pg_namespace s on s.oid = p.pronamespace
     where s.nspname = 'public' and p.prosrc ilike '%aprove a identidade%' and p.prorettype = 'trigger'::regtype
  loop
    d := pg_get_functiondef(f.oid);
    if d ilike '%provisorio_ate%' then raise notice '% já estava ajustada', f.proname; n := n + 1; continue; end if;
    d2 := regexp_replace(d,
      '(raise\s+exception\s+''Para ativar um seller[^;]*;)',
      'if not (new.provisorio_ate is not null and new.provisorio_ate between current_date and current_date + 7) then \1 end if;',
      'i');
    if d2 = d then raise exception 'Achei a função % mas não consegui ajustar. Mande para o Claude: select pg_get_functiondef(%::oid);', f.proname, f.oid; end if;
    execute d2; n := n + 1; raise notice 'ajustada: %', f.proname;
  end loop;
  if n = 0 then raise exception 'Não achei a regra do documento. Mande para o Claude o resultado de: select p.proname, p.prosrc from pg_proc p where p.prosrc ilike ''%%identidade%%'';'; end if;
end $$;

select 'ok' as resultado;
