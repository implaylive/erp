-- PASSO 2 · guardar a chave do Asaas no cofre (Vault) do Supabase
-- 1) Troque COLE_A_CHAVE_AQUI pela chave de PRODUÇÃO do Asaas (começa com $aact_prod_)
-- 2) Rode. A chave fica criptografada e só o banco consegue ler.
-- 3) Depois APAGUE a chave desta janela do SQL Editor (não salve o snippet).
select vault.create_secret('COLE_A_CHAVE_AQUI', 'asaas_api_key', 'Chave API do Asaas (IMPlay)');

-- Para TROCAR a chave depois, use:
-- select vault.update_secret((select id from vault.secrets where name = 'asaas_api_key'), 'NOVA_CHAVE');
