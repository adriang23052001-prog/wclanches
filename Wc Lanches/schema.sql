-- WC Lanches e Porções: execute uma única vez no SQL Editor do Supabase
create table settings(id int primary key default 1 check(id=1), nome text not null default 'WC LANCHES E PORÇÕES', whatsapp text not null default '5531997261064', taxa numeric not null default 0 check(taxa>=0), aberto boolean not null default true, horario text not null default '', endereco text not null default '', pontos_pedido int not null default 100 check(pontos_pedido>=0), meta int not null default 1000 check(meta>0), premio numeric not null default 30 check(premio>0));
insert into settings default values;
create table profiles(id uuid primary key references auth.users on delete cascade, nome text not null default '', telefone text not null default '', pontos int not null default 0, is_admin boolean not null default false);
create table categories(id serial primary key, nome text not null unique, ordem int not null default 0);
create table products(id serial primary key, category_id int not null references categories, nome text not null, descricao text not null default '', preco numeric(10,2) not null check(preco>0), foto text not null default '', ativo boolean not null default true);
create table orders(id bigserial primary key, user_id uuid not null references profiles, itens jsonb not null, subtotal numeric not null, desconto numeric not null, taxa numeric not null, total numeric not null, endereco text not null, pagamento text not null, obs text not null default '', status text not null default 'novo' check(status in('novo','preparando','entrega','concluido','cancelado')), criado timestamptz not null default now());
create table coupons(codigo text primary key, user_id uuid not null references profiles, valor numeric not null, origem bigint not null references orders, usado_em bigint references orders, criado timestamptz not null default now());
create table points_log(order_id bigint primary key references orders, user_id uuid not null, pontos int not null, criado timestamptz default now());

create function is_admin() returns boolean language sql stable security definer set search_path=public as $$ select coalesce((select is_admin from profiles where id=auth.uid()),false) $$;
create function novo_usuario() returns trigger language plpgsql security definer set search_path=public as $$
begin insert into profiles(id,nome,telefone) values(new.id,coalesce(new.raw_user_meta_data->>'nome',''),coalesce(new.raw_user_meta_data->>'telefone','')); return new; end $$;
create trigger ao_cadastrar after insert on auth.users for each row execute function novo_usuario();

-- Preços, desconto e total são calculados no servidor
create function fazer_pedido(p_itens jsonb,p_endereco text,p_pagamento text,p_obs text,p_cupom text) returns orders language plpgsql security definer set search_path=public as $$
declare s settings; i jsonb; p products; q int; lista jsonb:='[]'; sub numeric:=0; d numeric:=0; c coupons; o orders;
begin
 if auth.uid() is null then raise exception 'Faça login'; end if;
 select * into s from settings;
 if not s.aberto then raise exception 'A loja está fechada'; end if;
 if coalesce(trim(p_endereco),'')='' then raise exception 'Informe o endereço'; end if;
 for i in select * from jsonb_array_elements(p_itens) loop
  q:=(i->>'qtd')::int; select * into p from products where id=(i->>'id')::int and ativo;
  if p.id is null or q is null or q<1 or q>50 then raise exception 'Item indisponível ou quantidade inválida'; end if;
  sub:=sub+p.preco*q; lista:=lista||jsonb_build_object('nome',p.nome,'qtd',q,'preco',p.preco);
 end loop;
 if sub=0 then raise exception 'Carrinho vazio'; end if;
 if coalesce(p_cupom,'')<>'' then
  select * into c from coupons where codigo=upper(trim(p_cupom)) and user_id=auth.uid() and usado_em is null for update;
  if c.codigo is null then raise exception 'Cupom inválido ou já usado'; end if;
  d:=least(c.valor,sub);
 end if;
 insert into orders(user_id,itens,subtotal,desconto,taxa,total,endereco,pagamento,obs) values(auth.uid(),lista,sub,d,s.taxa,sub-d+s.taxa,p_endereco,p_pagamento,coalesce(p_obs,'')) returning * into o;
 if c.codigo is not null then update coupons set usado_em=o.id where codigo=c.codigo; end if;
 return o;
end $$;

create function mudar_status(p_id bigint,p_status text) returns void language plpgsql security definer set search_path=public as $$
declare o orders; s settings; saldo int;
begin
 if not is_admin() then raise exception 'Sem permissão'; end if;
 select * into o from orders where id=p_id for update;
 if o.status in('concluido','cancelado') then raise exception 'Pedido já encerrado'; end if;
 update orders set status=p_status where id=p_id;
 if p_status='cancelado' then update coupons set usado_em=null where usado_em=p_id; end if;
 if p_status='concluido' then
  select * into s from settings;
  insert into points_log(order_id,user_id,pontos) values(p_id,o.user_id,s.pontos_pedido); -- chave única impede duplicar
  update profiles set pontos=pontos+s.pontos_pedido where id=o.user_id returning pontos into saldo;
  while saldo>=s.meta loop
   insert into coupons(codigo,user_id,valor,origem) values('WC-'||upper(substr(replace(gen_random_uuid()::text,'-',''),1,10)),o.user_id,s.premio,p_id);
   saldo:=saldo-s.meta;
  end loop;
  update profiles set pontos=saldo where id=o.user_id;
 end if;
end $$;
revoke execute on function fazer_pedido,mudar_status from public,anon;
grant execute on function fazer_pedido,mudar_status to authenticated;

alter table settings enable row level security; alter table profiles enable row level security; alter table categories enable row level security; alter table products enable row level security; alter table orders enable row level security; alter table coupons enable row level security; alter table points_log enable row level security;
create policy a on settings for select using(true); create policy b on settings for update using(is_admin());
create policy a on categories for select using(true); create policy b on categories for all using(is_admin());
create policy a on products for select using(ativo or is_admin()); create policy b on products for all using(is_admin());
create policy a on profiles for select using(id=auth.uid() or is_admin());
create policy b on profiles for update using(id=auth.uid());
revoke insert,update,delete on profiles from anon,authenticated;
grant update(nome,telefone) on profiles to authenticated; -- pontos e is_admin ficam bloqueados
create policy a on orders for select using(user_id=auth.uid() or is_admin());
create policy a on coupons for select using(user_id=auth.uid() or is_admin());
create policy a on points_log for select using(is_admin());

insert into storage.buckets(id,name,public) values('fotos','fotos',true);
create policy fotos_admin on storage.objects for insert to authenticated with check(bucket_id='fotos' and public.is_admin());

-- Exemplos: ajuste nomes e preços no painel
insert into categories(nome,ordem) values('Lanches',1),('Porções',2),('Bebidas',3);
insert into products(category_id,nome,descricao,preco) values(1,'X-Burger','Pão, hambúrguer e queijo',18),(1,'X-Tudo','Hambúrguer, ovo, bacon, presunto, queijo e salada',28),(2,'Batata frita','Porção de 500 g',25),(3,'Refrigerante lata','350 ml',6);
