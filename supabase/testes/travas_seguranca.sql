-- =============================================================================
-- Teste das travas de segurança (migration 20261130000000_travas_seguranca).
-- NÃO é migration. Como o rls_abusos.sql, termina com um erro proposital que
-- mostra o relatório e DESFAZ tudo: o banco fica como estava.
--
--   npx supabase db query --remote --yes -f supabase/testes/travas_seguranca.sql
--
-- Parte A: abusos que devem ser bloqueados. Parte B: fluxos normais do app.
-- Todo item deve terminar em "-> OK".
-- =============================================================================

do $$
declare
  c1 uuid := '00000000-0000-0000-0000-0000000000e1'; -- cliente da mesa
  op uuid := '00000000-0000-0000-0000-0000000000e2'; -- operação (matrícula 999997)
  m1 uuid := gen_random_uuid(); cat uuid := gen_random_uuid(); it uuid := gen_random_uuid();
  com1 uuid := gen_random_uuid(); com2 uuid := gen_random_uuid();
  pRec uuid := gen_random_uuid(); pPrepVelho uuid := gen_random_uuid(); pPrepNovo uuid := gen_random_uuid();
  pPronto uuid := gen_random_uuid(); pEnt uuid := gen_random_uuid(); pEnt2 uuid := gen_random_uuid();
  iRec uuid := gen_random_uuid(); iVelho uuid := gen_random_uuid(); iNovo uuid := gen_random_uuid(); iEnt uuid := gen_random_uuid();
  n int; r text := E'RELATORIO TRAVAS\n';
begin
  -- 0. Dados (como dono, sem RLS nem travas) ----------------------------------
  insert into auth.users (id, aud, role, email, is_anonymous) values
    (c1, 'authenticated', 'authenticated', null, true),
    (op, 'authenticated', 'authenticated', '999997@restaurante.local', false);
  insert into funcionarios (usuario_id, matricula, nome, papel) values (op, '999997', 'Op Travas', 'operacao');
  insert into mesas (id, numero, ativa) values (m1, 9201, true);
  insert into categorias (id, nome) values (cat, 'Teste travas');
  insert into itens_cardapio (id, categoria_id, nome, preco_centavos) values (it, cat, 'Cerveja', 1500);
  insert into comandas (id, mesa_id) values (com1, m1);
  insert into sessoes_mesa (usuario_id, comanda_id) values (c1, com1);
  insert into pedidos (id, comanda_id, estado, estado_desde) values
    (pRec, com1, 'Recebido', now()),
    (pPrepVelho, com1, 'Preparando', now() - interval '1 hour'),
    (pPrepNovo, com1, 'Preparando', now() - interval '30 seconds'),
    (pPronto, com1, 'Pronto', now()),
    (pEnt, com1, 'Entregue', now()),
    (pEnt2, com1, 'Entregue', now());
  insert into itens_pedido (id, pedido_id, item_cardapio_id, nome_snapshot, quantidade, preco_centavos_snapshot) values
    (iRec, pRec, it, 'Cerveja', 2, 1500),
    (iVelho, pPrepVelho, it, 'Cerveja', 10, 1500),
    (iNovo, pPrepNovo, it, 'Cerveja', 3, 1500),
    (iEnt, pEnt, it, 'Cerveja', 1, 1500);

  -- ======================= PARTE A: cliente (abusos) ========================
  perform set_config('request.jwt.claims', json_build_object('sub', c1, 'role', 'authenticated', 'is_anonymous', true)::text, true);
  set local role authenticated;

  begin update itens_pedido set quantidade = 1 where id = iVelho;
    r := r || E'A1 cliente reduz 10->1 em Preparando há 1h: aceito -> FALHOU\n';
  exception when others then r := r || E'A1 cliente reduz itens fora da janela: bloqueado -> OK\n'; end;

  begin update itens_pedido set removido_em = now() where id = iVelho;
    r := r || E'A2 cliente remove item fora da janela: aceito -> FALHOU\n';
  exception when others then r := r || E'A2 cliente remove item fora da janela: bloqueado -> OK\n'; end;

  begin update pedidos set estado = 'Cancelado' where id = pPronto;
    r := r || E'A3 cliente cancela pedido Pronto: aceito -> FALHOU\n';
  exception when others then r := r || E'A3 cliente cancela pedido Pronto: bloqueado -> OK\n'; end;

  begin update pedidos set estado = 'Cancelado' where id = pPrepVelho;
    r := r || E'A4 cliente cancela Preparando fora da janela: aceito -> FALHOU\n';
  exception when others then r := r || E'A4 cliente cancela Preparando fora da janela: bloqueado -> OK\n'; end;

  begin update pedidos set estado = 'Pronto' where id = pPrepNovo;
    r := r || E'A5 cliente faz papel da cozinha (Preparando->Pronto): aceito -> FALHOU\n';
  exception when others then r := r || E'A5 cliente muda estado como a cozinha: bloqueado -> OK\n'; end;

  begin update pedidos set estado_desde = now() where id = pPrepVelho;
    r := r || E'A6 cliente reabre a janela mexendo no estado_desde: aceito -> FALHOU\n';
  exception when others then r := r || E'A6 cliente mexe no estado_desde: bloqueado -> OK\n'; end;

  begin insert into itens_pedido (pedido_id, item_cardapio_id, nome_snapshot, quantidade, preco_centavos_snapshot)
      values (pRec, it, 'Cerveja', 500, 1500);
    r := r || E'A7 cliente pede 500 unidades: aceito -> FALHOU\n';
  exception when others then r := r || E'A7 quantidade acima de 99: bloqueado -> OK\n'; end;

  begin insert into eventos_auditoria (ator_tipo, ator_id, tipo_evento, comanda_id) values ('cliente', c1::text, 'comanda_fechada', com1);
    r := r || E'A8 cliente grava evento de tipo da equipe: aceito -> FALHOU\n';
  exception when others then r := r || E'A8 cliente grava evento fora da lista: bloqueado -> OK\n'; end;

  begin insert into eventos_auditoria (ator_tipo, ator_id, tipo_evento, comanda_id, payload)
      values ('cliente', c1::text, 'pedido_criado', com1, jsonb_build_object('lixo', repeat('x', 20000)));
    r := r || E'A9 cliente grava payload de 20 KB: aceito -> FALHOU\n';
  exception when others then r := r || E'A9 payload acima de 8 KB: bloqueado -> OK\n'; end;

  -- ======================= PARTE B: cliente (fluxo normal) ==================
  begin update itens_pedido set quantidade = 3 where id = iRec; get diagnostics n = row_count;
    r := r || format(E'B1 cliente muda quantidade em Recebido: %s -> %s\n', n, case when n = 1 then 'OK' else 'FALHOU' end);
  exception when others then r := r || E'B1 cliente muda quantidade em Recebido: bloqueado -> FALHOU ' || sqlerrm || E'\n'; end;

  begin update itens_pedido set quantidade = 2 where id = iNovo; get diagnostics n = row_count;
    r := r || format(E'B2 cliente muda quantidade em Preparando há 30 s: %s -> %s\n', n, case when n = 1 then 'OK' else 'FALHOU' end);
  exception when others then r := r || E'B2 dentro da janela: bloqueado -> FALHOU ' || sqlerrm || E'\n'; end;

  begin update pedidos set estado = 'EdicaoSolicitada', estado_anterior = 'Pronto', estado_desde = now() where id = pPronto; get diagnostics n = row_count;
    r := r || format(E'B3 cliente chama garçom no Pronto: %s -> %s\n', n, case when n = 1 then 'OK' else 'FALHOU' end);
  exception when others then r := r || E'B3 chamar garçom: bloqueado -> FALHOU ' || sqlerrm || E'\n'; end;

  begin update pedidos set estado = 'Cancelado', estado_desde = now(), cancelamento_motivo = 'cliente_janela_livre' where id = pPrepNovo; get diagnostics n = row_count;
    r := r || format(E'B4 cliente cancela Preparando dentro da janela: %s -> %s\n', n, case when n = 1 then 'OK' else 'FALHOU' end);
  exception when others then r := r || E'B4 cancelar na janela: bloqueado -> FALHOU ' || sqlerrm || E'\n'; end;

  begin insert into eventos_auditoria (ator_tipo, ator_id, tipo_evento, comanda_id) values ('cliente', c1::text, 'pedido_cancelado', com1);
    r := r || E'B5 cliente registra pedido_cancelado da própria conta -> OK\n';
  exception when others then r := r || E'B5 evento normal do cliente: bloqueado -> FALHOU ' || sqlerrm || E'\n'; end;

  begin update comandas set estado = 'AguardandoPagamento', ultima_atividade_em = now() where id = com1; get diagnostics n = row_count;
    r := r || format(E'B6 cliente avisa "já paguei": %s -> %s\n', n, case when n = 1 then 'OK' else 'FALHOU' end);
  exception when others then r := r || E'B6 já paguei: bloqueado -> FALHOU ' || sqlerrm || E'\n'; end;

  begin update comandas set estado = 'Aberta' where id = com1;
    r := r || E'A10 cliente reabre a conta depois do "já paguei": aceito -> FALHOU\n';
  exception when others then r := r || E'A10 cliente reabre a própria conta: bloqueado -> OK\n'; end;

  begin update itens_pedido set quantidade = 1 where id = iRec;
    r := r || E'A11 cliente edita item depois do "já paguei": aceito -> FALHOU\n';
  exception when others then r := r || E'A11 cliente edita com a conta em pagamento: bloqueado -> OK\n'; end;

  -- ======================= PARTE C: equipe ==================================
  reset role;
  perform set_config('request.jwt.claims', json_build_object('sub', op, 'role', 'authenticated', 'email', '999997@restaurante.local')::text, true);
  set local role authenticated;

  begin update pedidos set estado = 'Cancelado' where id = pEnt;
    r := r || E'A12 funcionário cancela pedido Entregue: aceito -> FALHOU\n';
  exception when others then r := r || E'A12 funcionário cancela Entregue: bloqueado -> OK\n'; end;

  begin update itens_pedido set removido_em = now() where id = iEnt;
    r := r || E'A13 funcionário remove item de pedido Entregue: aceito -> FALHOU\n';
  exception when others then r := r || E'A13 funcionário mexe em item entregue: bloqueado -> OK\n'; end;

  begin update comandas set estado = 'Aberta' where id = com1; get diagnostics n = row_count;
    r := r || format(E'B7 caixa reabre conta em pagamento: %s -> %s\n', n, case when n = 1 then 'OK' else 'FALHOU' end);
  exception when others then r := r || E'B7 caixa reabre: bloqueado -> FALHOU ' || sqlerrm || E'\n'; end;

  begin update pedidos set estado = 'Preparando', estado_desde = now() where id = pRec; get diagnostics n = row_count;
    r := r || format(E'B8 cozinha aceita pedido: %s -> %s\n', n, case when n = 1 then 'OK' else 'FALHOU' end);
  exception when others then r := r || E'B8 cozinha aceita: bloqueado -> FALHOU ' || sqlerrm || E'\n'; end;

  begin update comandas set estado = 'Paga' where id = com1; get diagnostics n = row_count;
    r := r || format(E'B9 caixa marca como paga: %s -> %s\n', n, case when n = 1 then 'OK' else 'FALHOU' end);
  exception when others then r := r || E'B9 marcar paga: bloqueado -> FALHOU ' || sqlerrm || E'\n'; end;

  begin update comandas set estado = 'Aberta' where id = com1;
    r := r || E'A14 funcionário volta conta Paga para Aberta: aceito -> FALHOU\n';
  exception when others then r := r || E'A14 conta paga volta a aberta: bloqueado -> OK\n'; end;

  begin update pedidos set estado = 'Finalizado', estado_desde = now() where id in (pEnt, pEnt2); get diagnostics n = row_count;
    r := r || format(E'B10 fechar mesa finaliza os entregues: %s -> %s\n', n, case when n = 2 then 'OK' else 'FALHOU' end);
  exception when others then r := r || E'B10 finalizar: bloqueado -> FALHOU ' || sqlerrm || E'\n'; end;

  begin update comandas set estado = 'Fechada' where id = com1; get diagnostics n = row_count;
    r := r || format(E'B11 garçom fecha a mesa: %s -> %s\n', n, case when n = 1 then 'OK' else 'FALHOU' end);
  exception when others then r := r || E'B11 fechar: bloqueado -> FALHOU ' || sqlerrm || E'\n'; end;

  begin update comandas set estado = 'Aberta' where id = com1;
    r := r || E'A15 funcionário reabre conta Fechada: aceito -> FALHOU\n';
  exception when others then r := r || E'A15 conta fechada reabre: bloqueado -> OK\n'; end;

  begin update pedidos set estado = 'Cancelado' where id = pEnt;
    r := r || E'A16 funcionário cancela pedido Finalizado: aceito -> FALHOU\n';
  exception when others then r := r || E'A16 pedido finalizado volta: bloqueado -> OK\n'; end;

  -- ======================= PARTE D: limite de pedidos ======================
  reset role;
  insert into comandas (id, mesa_id) values (com2, m1);
  insert into sessoes_mesa (usuario_id, comanda_id) values (c1, com2);
  perform set_config('request.jwt.claims', json_build_object('sub', c1, 'role', 'authenticated', 'is_anonymous', true)::text, true);
  set local role authenticated;

  begin
    insert into pedidos (comanda_id, criado_por) select com2, c1 from generate_series(1, 10);
    r := r || E'B12 cliente envia 10 pedidos em 5 min -> OK\n';
  exception when others then r := r || E'B12 10 pedidos: bloqueado -> FALHOU ' || sqlerrm || E'\n'; end;

  begin insert into pedidos (comanda_id, criado_por) values (com2, c1);
    r := r || E'A17 cliente envia o 11º pedido em 5 min: aceito -> FALHOU\n';
  exception when others then r := r || E'A17 rajada de pedidos: bloqueado -> OK\n'; end;

  reset role;
  -- A API do Supabase corta mensagens longas: mostra o resumo e só o que falhou.
  raise exception 'RESUMO: % OK, % FALHOU%',
    (select count(*) from regexp_split_to_table(r, E'\n') l where l like '%-> OK%'),
    (select count(*) from regexp_split_to_table(r, E'\n') l where l like '%FALHOU%'),
    coalesce(E'\n' || (select string_agg(l, E'\n') from regexp_split_to_table(r, E'\n') l where l like '%FALHOU%'), '');
end $$;
