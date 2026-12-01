# Base IMPlay e Robô do Discord: como ligar (v105)

Nenhuma chave do Supabase sai do ERP. O Base e o robô recebem, cada um, um segredo próprio que só serve para uma coisa.

## 1. Casting e Fornecedores (Base no Railway)

No ERP, os itens **Casting ↗** e **Fornecedores ↗** abrem:

```
https://implay-base-production.up.railway.app/sso#t=<ingresso>&to=/casting
```

O ingresso tem o formato `<payload>.<assinatura>`:

- `payload`: JSON em base64url, com `{email, nome, papel, exp, n}`;
- `exp`: validade em segundos Unix, de 2 minutos;
- `n`: código de uso único;
- `assinatura`: HMAC-SHA256 do texto `payload`, em hex, feito com o segredo `sso_base`.

### O que muda no Base (rota `/sso`)

1. Ler `t` e `to` do `#` com um pequeno JS na página `/sso`, e mandar os dois por POST para o servidor.
2. No servidor:
   - conferir a assinatura com a variável `ERP_SSO_SECRET`;
   - conferir que `exp` ainda não passou;
   - conferir que `n` nunca foi usado (guardar os usados por 5 minutos);
   - aceitar só `papel` igual a `socio`, `basico` ou `operador`.
3. Se tudo estiver certo, criar a sessão do Base para o `email` e redirecionar para `to`. Aceitar só caminhos que comecem com `/`.

**Variáveis a remover do Railway:** `SUPABASE_URL` e `SUPABASE_KEY` não são mais necessárias para o login.

Exemplo em Node:

```js
const crypto = require("crypto");
function lerIngresso(t) {
  const [p, sig] = String(t).split(".");
  const ok = crypto.createHmac("sha256", process.env.ERP_SSO_SECRET).update(p).digest("hex");
  if (!sig || sig.length !== ok.length || !crypto.timingSafeEqual(Buffer.from(sig), Buffer.from(ok))) return null;
  const d = JSON.parse(Buffer.from(p.replace(/-/g, "+").replace(/_/g, "/"), "base64").toString("utf8"));
  if (d.exp < Date.now() / 1000) return null;
  if (!["socio", "basico", "operador"].includes(d.papel)) return null;
  return d; // {email, nome, papel, exp, n}: falta checar se "n" já foi usado
}
```

Exemplo em Python:

```python
import hmac, hashlib, base64, json, time, os
def ler_ingresso(t):
    p, _, sig = t.partition(".")
    ok = hmac.new(os.environ["ERP_SSO_SECRET"].encode(), p.encode(), hashlib.sha256).hexdigest()
    if not hmac.compare_digest(sig, ok): return None
    d = json.loads(base64.urlsafe_b64decode(p + "=" * (-len(p) % 4)))
    if d["exp"] < time.time() or d["papel"] not in ("socio", "basico", "operador"): return None
    return d
```

## 2. Robô do Discord

O robô chama uma única função do banco. Ele usa a chave **pública** do ERP (a mesma que já aparece no site) mais a **chave do robô**, que só serve para estes comandos de consulta.

```js
const { createClient } = require("@supabase/supabase-js");
const db = createClient("https://agdqlnaedojcgivwluty.supabase.co", "<chave pública do ERP>");
const { data } = await db.rpc("imp_robo", {
  p_chave: process.env.ROBO_CHAVE,     // chave do robô
  p_discord: interaction.user.id,       // quem deu o comando
  p_cmd: "lives",                       // quem_sou | lives | live | pendencias | escala
  p_args: { dia: "hoje" }               // {dia:"hoje"|"amanha"|"AAAA-MM-DD"} · {numero:160} · {nome:"Luana"}
});
// data = {ok:true, pedido_por:"Thiago", resultado:[...]}  ou  {ok:false, erro:"..."}
```

**Quem pode usar:** só quem tem o Discord ligado no ERP, em Equipe › 🤖 Robô, e é sócio, básico ou operador ativo. Todo comando fica registrado com quem pediu. A lista aparece no ERP, na mesma tela.

**Hoje o robô só consulta.** Comandos que criam ou mudam algo precisam de aprovação do Tae e entram depois.

## Onde estão os segredos

Os dois segredos são gerados pelo `sql/implay_sso_robo.sql`. Só um sócio vê, no SQL Editor do Supabase:

```sql
select nome, valor from imp_segredos;
```

- `sso_base` → vai para a variável `ERP_SSO_SECRET` no Railway do Base.
- `robo_discord` → vai para a variável `ROBO_CHAVE` do robô.

**Para trocar um segredo** (se vazar):

```sql
update imp_segredos set valor = encode(gen_random_bytes(32),'hex') where nome = 'sso_base';
```

Depois, atualizar a variável correspondente no Railway.
