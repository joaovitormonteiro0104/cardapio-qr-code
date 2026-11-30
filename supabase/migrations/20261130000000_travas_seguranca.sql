-- =============================================================================
-- Travas de segurança (revisão de 2026-11-30, decisão 27 do AGENTS.md §15).
--
-- A avaliação de segurança mostrou que, chamando a API direto (sem as telas):
--   * o cliente reduzia/removia itens de pedido em preparo a qualquer momento
--     (ex.: pedir 10 cervejas e baixar para 1 depois de servidas);
--   * o cliente cancelava pedido Pronto e mudava o estado para Preparando/Pronto;
--   * o cliente reabria a própria conta depois do "já paguei";
--   * qualquer funcionário cancelava pedido já Entregue ou voltava conta Paga/
--     Fechada (fraude interna, só ficava na auditoria);
--   * não havia limite de quantidade nem de pedidos por minuto;
--   * o cliente gravava eventos de auditoria de qualquer tipo.
--
-- EXCEÇÃO CONSCIENTE ao "nada de regra de negócio em trigger/RLS" (§3/§7),
-- aprovada pelo dono do produto como a decisão 19: aqui fica só o mínimo para
-- o banco não aceitar dinheiro errado. A regra completa (máquina de estados,
-- mensagens, janela exibida ao cliente) continua em src/domain/*.
--
-- Quem roda sem auth.uid() (migrations, Edge Function com service_role,
-- painel do Supabase) não passa pelas travas de cliente; as travas de estado
-- final valem para todos os usuários logados.
-- =============================================================================


-- 1. Janela livre do cliente (espelho de src/domain/pedido/edicao.ts) ---------
-- Recebido: sempre. Preparando: até janela_edicao_preparando_min minutos depois
-- de a cozinha aceitar, com 30 s de tolerância para relógio de celular atrasado.
create function public.janela_livre_aberta(p_estado text, p_desde timestamptz) returns boolean
language sql stable security definer set search_path = public as $$
  select p_estado = 'Recebido'
      or (p_estado = 'Preparando'
          and now() < p_desde
                     + make_interval(mins => coalesce((select valor::int from configuracoes
                                                        where chave = 'janela_edicao_preparando_min'), 0))
                     + interval '30 seconds')
$$;

comment on function public.janela_livre_aberta(text, timestamptz) is
  'true se o cliente ainda pode mudar o pedido sem o garçom (Recebido, ou Preparando dentro da janela configurada + 30 s).';

revoke execute on function public.janela_livre_aberta(text, timestamptz) from public, anon;
grant  execute on function public.janela_livre_aberta(text, timestamptz) to authenticated;


-- Erro padrão das travas: o app mostra uma mensagem genérica e recarrega.
create function public.recusar(mensagem text) returns void
language plpgsql as $$
begin
  raise exception using errcode = '42501', message = mensagem;
end $$;

revoke execute on function public.recusar(text) from public, anon;
grant  execute on function public.recusar(text) to authenticated;


-- 2. Pedidos -------------------------------------------------------------------
create function public.trava_pedidos() returns trigger
language plpgsql set search_path = public as $$
declare
  estado_conta text;
begin
  if auth.uid() is null then return new; end if;

  -- Para todos (cliente e equipe): pedido encerrado não volta.
  if old.estado in ('Finalizado', 'Cancelado') and new.estado is distinct from old.estado then
    perform recusar('Pedido encerrado não muda mais.');
  end if;
  if old.estado = 'Entregue' and new.estado not in ('Entregue', 'Finalizado') then
    perform recusar('Pedido entregue não pode ser cancelado nem voltar.');
  end if;

  if public.papel_atual() is not null then return new; end if;

  -- Cliente: toda mudança é uma transição de estado (nada de mexer só no
  -- estado_desde para "reabrir" a janela).
  if new.estado = old.estado then
    perform recusar('O cliente só muda o pedido cancelando ou chamando o garçom.');
  end if;

  select estado into estado_conta from comandas where id = old.comanda_id;
  if estado_conta is distinct from 'Aberta' then
    perform recusar('A conta já foi enviada para pagamento.');
  end if;

  if new.estado = 'Cancelado' and public.janela_livre_aberta(old.estado, old.estado_desde) then
    return new;
  end if;
  if new.estado = 'EdicaoSolicitada'
     and old.estado in ('Recebido', 'Preparando', 'Pronto')
     and new.estado_anterior = old.estado then
    return new;
  end if;

  perform recusar('Mudança de pedido não permitida ao cliente.');
  return null;
end $$;

create trigger trava_pedidos before update on public.pedidos
  for each row execute function public.trava_pedidos();


-- Pedido novo do cliente: no máximo 10 a cada 5 minutos por celular.
create function public.limita_pedidos_cliente() returns trigger
language plpgsql set search_path = public as $$
begin
  if auth.uid() is null or public.papel_atual() is not null then return new; end if;
  if (select count(*) from pedidos
      where criado_por = auth.uid() and criado_em > now() - interval '5 minutes') >= 10 then
    perform recusar('Muitos pedidos seguidos. Aguarde alguns minutos ou chame um atendente.');
  end if;
  return new;
end $$;

create trigger limita_pedidos_cliente before insert on public.pedidos
  for each row execute function public.limita_pedidos_cliente();


-- 3. Itens do pedido -----------------------------------------------------------
-- Quantidade de 1 a 99 (o seletor do app vai até 99). "not valid": não
-- reprocessa linhas antigas, mas vale para tudo que entrar ou mudar.
alter table public.itens_pedido
  add constraint itens_pedido_quantidade_max check (quantidade <= 99) not valid;

create function public.trava_itens_pedido() returns trigger
language plpgsql set search_path = public as $$
declare
  p record;
  estado_conta text;
begin
  if auth.uid() is null then return new; end if;

  select estado, estado_desde, comanda_id into p from pedidos where id = old.pedido_id;
  if p.estado in ('Entregue', 'Finalizado', 'Cancelado') then
    perform recusar('Pedido encerrado não muda mais.');
  end if;

  if public.papel_atual() is not null then return new; end if;

  -- Cliente: só dentro da janela livre, com a conta aberta, e item removido não volta.
  if old.removido_em is not null then
    perform recusar('Item removido não volta.');
  end if;
  select estado into estado_conta from comandas where id = p.comanda_id;
  if estado_conta is distinct from 'Aberta' then
    perform recusar('A conta já foi enviada para pagamento.');
  end if;
  if not public.janela_livre_aberta(p.estado, p.estado_desde) then
    perform recusar('O prazo para mudar sem o garçom acabou.');
  end if;
  return new;
end $$;

create trigger trava_itens_pedido before update on public.itens_pedido
  for each row execute function public.trava_itens_pedido();


-- Pedido com no máximo 50 linhas (o cardápio inteiro cabe com folga).
create function public.limita_linhas_pedido() returns trigger
language plpgsql set search_path = public as $$
begin
  if auth.uid() is null then return new; end if;
  if (select count(*) from itens_pedido where pedido_id = new.pedido_id) >= 50 then
    perform recusar('Pedido com itens demais.');
  end if;
  return new;
end $$;

create trigger limita_linhas_pedido before insert on public.itens_pedido
  for each row execute function public.limita_linhas_pedido();


-- 4. Contas (comandas) ---------------------------------------------------------
create function public.trava_comandas() returns trigger
language plpgsql set search_path = public as $$
begin
  if auth.uid() is null then return new; end if;

  -- Para todos: conta fechada não reabre nem muda a observação; conta paga só fecha.
  if old.estado = 'Fechada'
     and (new.estado is distinct from old.estado or new.observacao is distinct from old.observacao) then
    perform recusar('Conta fechada não muda mais.');
  end if;
  if old.estado = 'Paga' and new.estado not in ('Paga', 'Fechada') then
    perform recusar('Conta paga só pode ser fechada.');
  end if;

  -- Cliente: depois do "já paguei" quem reabre é o caixa (decisão 20).
  if public.papel_atual() is null
     and old.estado = 'AguardandoPagamento' and new.estado = 'Aberta' then
    perform recusar('Para reabrir a conta, chame um atendente.');
  end if;
  return new;
end $$;

create trigger trava_comandas before update on public.comandas
  for each row execute function public.trava_comandas();


-- 5. Auditoria: o cliente só grava os eventos que o app dele gera --------------
-- e só sobre a própria conta. Payload com no máximo 8 KB para todos.
alter policy "autenticado registra evento de auditoria" on public.eventos_auditoria
  with check (
    pg_column_size(payload) <= 8192
    and (
      (ator_tipo = 'funcionario'
        and public.papel_atual() is not null
        and ator_id = split_part((select auth.jwt()) ->> 'email', '@', 1))
      or (ator_tipo = 'cliente'
        and ator_id = (select auth.uid())::text
        and tipo_evento in (
          'comanda_aberta', 'cliente_entrou', 'comanda_observacao_editada', 'comanda_estado_alterado',
          'pedido_criado', 'pedido_cancelado', 'pedido_edicao_solicitada',
          'item_pedido_quantidade_alterada', 'item_pedido_removido'
        )
        and comanda_id in (select public.minhas_comandas()))
      or (ator_tipo = 'sistema' and public.papel_atual() is not null)
    )
  );
