-- Programação de Instrutores (v2.06) — parte 3: conclusão da programação do mês (por Centro de Treinamento)

create or replace function public.prog_concluir(p_ct uuid, p_mes integer, p_ano integer)
returns jsonb language plpgsql security definer set search_path to 'public','extensions','pg_temp' as $fn$
declare
  v_uid uuid := auth.uid(); v_usuario uuid;
  v_ini date := make_date(p_ano, p_mes, 1);
  v_fim date := (make_date(p_ano, p_mes, 1) + interval '1 month - 1 day')::date;
  v_scope uuid[]; v_tr record; v_t turmas; v_o record; v_mv record; v_ag agendamentos;
  v_pos int; v_atual uuid; v_inst uuid; v_conf text; v_url text; v_secret text; v_datas jsonb; v_ds jsonb; v_agid uuid;
  v_d text; v_para uuid; v_cal text; v_todos boolean; v_emp_de text; v_emp_para text; v_orc_para text; v_lista text; v_corpo text;
  v_n_novos int := 0; v_n_trocas int := 0; v_n_mant int := 0; v_n_cancel int := 0;
begin
  if not prog_pode(v_uid, 'update') then raise exception 'Sem permissão para concluir a programação de instrutores.'; end if;
  if p_mes not between 1 and 12 then raise exception 'Mês inválido.'; end if;
  if exists (select 1 from programacao_instrutores_mes m where m.centro_treinamento_id = p_ct and m.mes = p_mes and m.ano = p_ano) then
    raise exception 'A programação deste mês já foi concluída para este Centro de Treinamento.';
  end if;
  select id into v_usuario from usuarios_sistema where user_id = v_uid;
  select valor into v_url from config_sistema where chave = 'supabase_url';
  select valor into v_secret from config_sistema where chave = 'internal_push_secret';

  drop table if exists _prog_old; drop table if exists _prog_mov;
  create temp table _prog_old (turma_id uuid, pos int, instrutor_id uuid) on commit drop;
  create temp table _prog_mov (instrutor_id uuid, de_turma uuid, para_turma uuid, ds_old jsonb, datas_old jsonb) on commit drop;

  select coalesce(array_agg(t.id), '{}'::uuid[]) into v_scope
    from turmas t left join tipos_treinamento tt on tt.id = t.tipo_treinamento_id
   where t.centro_treinamento_id = p_ct and t.data_inicio between v_ini and v_fim
     and t.status not in ('Cancelada','Concluida','Concluída')
     and not coalesce(tt.somente_locacao_espaco, false);

  -- A) aplica as trocas pendentes nas vagas (o instrutor anterior fica guardado para o cancelamento)
  for v_tr in select tr.* from programacao_instrutores_trocas tr where tr.turma_id = any(v_scope) loop
    select * into v_t from turmas where id = v_tr.turma_id for update;
    v_atual := _prog_slot(v_t, v_tr.posicao);
    insert into _prog_old values (v_t.id, v_tr.posicao, v_atual);
    execute format('update turmas set instrutor%s_id = %L, agenda_instrutor%s = %L where id = %L',
      v_tr.posicao, v_tr.instrutor_novo_id, v_tr.posicao,
      case when v_tr.instrutor_novo_id is null then (case when v_tr.posicao = 1 then 'A agendar' else 'Não aplicável' end) else 'Em programação' end,
      v_t.id);
    v_n_trocas := v_n_trocas + 1;
  end loop;

  -- B) conflitos: o mesmo instrutor em duas turmas no mesmo dia (turmas do mesmo grupo contam como um treinamento) ou bloqueado
  select string_agg(distinct format('%s em %s (turmas %s e %s)', i.nome, to_char(g::date,'DD/MM/YYYY'), coalesce(t1.identificacao,'—'), coalesce(t2.identificacao,'—')), '; ')
    into v_conf
    from turmas t1
    cross join lateral (select k, _prog_slot(t1, k) as inst, _prog_agenda_slot(t1, k) as ag from generate_series(1,4) k) s
    cross join lateral generate_series(t1.data_inicio::timestamp, coalesce(t1.data_fim, t1.data_inicio)::timestamp, interval '1 day') g
    join turmas t2 on t2.id <> t1.id and t2.status <> 'Cancelada' and g::date between t2.data_inicio and coalesce(t2.data_fim, t2.data_inicio)
                  and (t1.grupo_id is null or t2.grupo_id is distinct from t1.grupo_id)
                  and s.inst in (t2.instrutor1_id, t2.instrutor2_id, t2.instrutor3_id, t2.instrutor4_id)
    join instrutores i on i.id = s.inst
   where t1.id = any(v_scope) and s.ag = 'Em programação' and s.inst is not null;
  if v_conf is not null then raise exception 'CONFLITO: instrutor já alocado no mesmo dia em outra turma: %', v_conf; end if;

  select string_agg(distinct format('%s bloqueado em %s (turma %s)', i.nome, to_char(g::date,'DD/MM/YYYY'), coalesce(t1.identificacao,'—')), '; ')
    into v_conf
    from turmas t1
    cross join lateral (select k, _prog_slot(t1, k) as inst, _prog_agenda_slot(t1, k) as ag from generate_series(1,4) k) s
    cross join lateral generate_series(t1.data_inicio::timestamp, coalesce(t1.data_fim, t1.data_inicio)::timestamp, interval '1 day') g
    join instrutores i on i.id = s.inst
   where t1.id = any(v_scope) and s.ag = 'Em programação' and s.inst is not null
     and (i.dias_status ->> (g::date)::text) = 'bloqueado';
  if v_conf is not null then raise exception 'BLOQUEIO: %', v_conf; end if;

  -- C) instrutores que saem de uma turma: cancelamento, ou "troca de empresa" quando entram em outra turma no mesmo dia
  for v_o in select o.* from _prog_old o where o.instrutor_id is not null loop
    select * into v_t from turmas where id = v_o.turma_id;
    continue when _troca_pos_instrutor(v_t, v_o.instrutor_id) <> 0;
    select * into v_ag from agendamentos where turma_id = v_o.turma_id and instrutor_id = v_o.instrutor_id limit 1;
    if v_ag.id is null then
      continue;
    end if;

    v_para := null;
    select t2.id into v_para from turmas t2
     where t2.id = any(v_scope) and t2.id <> v_o.turma_id
       and (v_t.grupo_id is null or t2.grupo_id is distinct from v_t.grupo_id)
       and ((t2.agenda_instrutor1 = 'Em programação' and t2.instrutor1_id = v_o.instrutor_id)
         or (t2.agenda_instrutor2 = 'Em programação' and t2.instrutor2_id = v_o.instrutor_id)
         or (t2.agenda_instrutor3 = 'Em programação' and t2.instrutor3_id = v_o.instrutor_id)
         or (t2.agenda_instrutor4 = 'Em programação' and t2.instrutor4_id = v_o.instrutor_id))
       and exists (select 1 from jsonb_array_elements_text(coalesce(v_ag.datas,'[]'::jsonb)) x(d)
                    where x.d::date between t2.data_inicio and coalesce(t2.data_fim, t2.data_inicio)
                      and coalesce(v_ag.datas_status -> x.d ->> 'status','') = 'confirmado')
     limit 1;

    if v_para is not null then
      insert into _prog_mov values (v_o.instrutor_id, v_o.turma_id, v_para, coalesce(v_ag.datas_status,'{}'::jsonb), coalesce(v_ag.datas,'[]'::jsonb));
      for v_d in select jsonb_array_elements_text(coalesce(v_ag.datas,'[]'::jsonb)) loop
        insert into instrutor_confirmacao_log (instrutor_id, turma_id, agendamento_id, data_treinamento, tipo_evento, justificativa, usuario_sistema_id)
          values (v_o.instrutor_id, v_o.turma_id, null, v_d::date, 'instrutor_removido', 'Troca de empresa (programação mensal)', v_usuario);
        if not exists (select 1 from turmas t3 where t3.id = v_para and v_d::date between t3.data_inicio and coalesce(t3.data_fim, t3.data_inicio))
           and not exists (select 1 from agendamentos a where a.instrutor_id = v_o.instrutor_id and a.id <> v_ag.id and coalesce(a.datas,'[]'::jsonb) ? v_d) then
          update instrutores set dias_status = jsonb_set(coalesce(dias_status,'{}'::jsonb), array[v_d], to_jsonb('disponivel'::text))
           where id = v_o.instrutor_id and coalesce(dias_status ->> v_d,'disponivel') in ('agendado','aguardando','pre_agendamento');
        end if;
      end loop;
      delete from agendamentos where id = v_ag.id;
    else
      perform _troca_tirar_instrutor(v_o.turma_id, v_o.instrutor_id, 'Programação mensal', v_usuario);
      v_n_cancel := v_n_cancel + 1;
    end if;
  end loop;

  -- D) envia as vagas "Em programação" (convite de confirmação ao instrutor) ou mantém o dia na troca de empresa
  for v_t in select * from turmas where id = any(v_scope) order by data_inicio, identificacao loop
    for v_pos in 1..4 loop
      v_inst := _prog_slot(v_t, v_pos);
      continue when v_inst is null or _prog_agenda_slot(v_t, v_pos) is distinct from 'Em programação';
      v_datas := _troca_datas(v_t, null);
      continue when v_datas is null or jsonb_array_length(v_datas) = 0;

      select * into v_mv from _prog_mov where instrutor_id = v_inst and para_turma = v_t.id limit 1;

      if v_mv.instrutor_id is not null then
        v_ds := '{}'::jsonb;
        for v_d in select jsonb_array_elements_text(v_datas) loop
          if coalesce(v_mv.ds_old -> v_d ->> 'status','') = 'confirmado' then
            v_ds := v_ds || jsonb_build_object(v_d, jsonb_build_object('status','confirmado',
              'justificativa','Mantido na programação mensal (troca de empresa)','automatico',true));
          end if;
        end loop;
        v_todos := not exists (select 1 from jsonb_array_elements_text(v_datas) x(d) where not (v_ds ? x.d));
        insert into agendamentos (instrutor_id, turma_id, datas, datas_status, horario, status, tipo_treinamento_id, centro_treinamento_id)
          values (v_inst, v_t.id, v_datas, v_ds, v_t.horario, 'Aguardando', v_t.tipo_treinamento_id, v_t.centro_treinamento_id)
          returning id into v_agid;
        v_cal := case when coalesce(v_t.eh_pre_agendamento,false) then 'pre_agendamento' else 'agendado' end;
        v_lista := null;
        for v_d in select jsonb_array_elements_text(v_datas) loop
          if v_ds ? v_d then
            update instrutores set dias_status = jsonb_set(coalesce(dias_status,'{}'::jsonb), array[v_d], to_jsonb(v_cal)) where id = v_inst;
            v_lista := coalesce(v_lista || ', ', '') || to_char(v_d::date,'DD/MM');
          end if;
          insert into instrutor_confirmacao_log (instrutor_id, turma_id, agendamento_id, data_treinamento, tipo_evento, resposta, justificativa, usuario_sistema_id)
            values (v_inst, v_t.id, v_agid, v_d::date, case when v_ds ? v_d then 'instrutor_incluido' else 'solicitacao_confirmacao' end,
                    case when v_ds ? v_d then 'confirmado' else null end,
                    case when v_ds ? v_d then 'Mantido na troca de empresa (programação mensal)' else 'Aguardando confirmação do instrutor' end, v_usuario);
        end loop;
        execute format('update turmas set agenda_instrutor%s = %L where id = %L', v_pos,
          case when v_todos then 'Agendado' else 'Aguardando confirmação' end, v_t.id);

        select e.nome into v_emp_de from turmas td join orcamentos od on od.id = td.orcamento_id left join empresas e on e.id = od.empresa_id where td.id = v_mv.de_turma;
        select e.nome, o.numero into v_emp_para, v_orc_para from orcamentos o left join empresas e on e.id = o.empresa_id where o.id = v_t.orcamento_id;
        if v_url is not null and v_secret is not null and v_lista is not null then
          v_corpo := 'Seu treinamento do dia ' || v_lista || ' foi mantido, com troca de '
            || case when coalesce(v_emp_de,'') = coalesce(v_emp_para,'') then 'turma' else 'empresa' end
            || ': de ' || coalesce(v_emp_de,'—') || ' para ' || coalesce(v_emp_para,'—')
            || ' (orçamento ' || coalesce(v_orc_para,'—') || ', turma ' || coalesce(v_t.identificacao,'—') || ').';
          perform net.http_post(
            url := v_url || '/functions/v1/notificar-agenda',
            headers := jsonb_build_object('Content-Type','application/json','x-internal-secret', v_secret),
            body := jsonb_build_object('instrutor_id', v_inst, 'titulo', 'Treinamento mantido com troca de empresa', 'corpo', v_corpo, 'forcar_mensagem', true));
        end if;
        v_n_mant := v_n_mant + 1;
      else
        select id into v_agid from agendamentos where turma_id = v_t.id and instrutor_id = v_inst limit 1;
        if v_agid is null then
          insert into agendamentos (instrutor_id, turma_id, datas, horario, status, tipo_treinamento_id, centro_treinamento_id)
            values (v_inst, v_t.id, v_datas, v_t.horario, 'Aguardando', v_t.tipo_treinamento_id, v_t.centro_treinamento_id)
            returning id into v_agid;
        else
          update agendamentos set datas = v_datas, datas_status = '{}'::jsonb, status = 'Aguardando' where id = v_agid;
        end if;
        execute format('update turmas set agenda_instrutor%s = %L where id = %L', v_pos, 'Aguardando confirmação', v_t.id);
        for v_d in select jsonb_array_elements_text(v_datas) loop
          update instrutores set dias_status = jsonb_set(coalesce(dias_status,'{}'::jsonb), array[v_d], to_jsonb('aguardando'::text))
           where id = v_inst and coalesce(dias_status ->> v_d, 'disponivel') <> 'agendado';
          insert into instrutor_confirmacao_log (instrutor_id, turma_id, agendamento_id, data_treinamento, tipo_evento, usuario_sistema_id)
            values (v_inst, v_t.id, v_agid, v_d::date, 'solicitacao_confirmacao', v_usuario);
        end loop;
        v_n_novos := v_n_novos + 1;
      end if;
    end loop;
  end loop;

  -- E) encerra: limpa as trocas pendentes do mês e registra a conclusão
  delete from programacao_instrutores_trocas where turma_id = any(v_scope);
  insert into programacao_instrutores_mes (centro_treinamento_id, mes, ano, concluida_por, resumo)
    values (p_ct, p_mes, p_ano, v_usuario,
      jsonb_build_object('turmas', coalesce(array_length(v_scope,1),0), 'convites', v_n_novos, 'trocas', v_n_trocas,
                         'cancelamentos', v_n_cancel, 'mantidos_troca_empresa', v_n_mant));
  return jsonb_build_object('turmas', coalesce(array_length(v_scope,1),0), 'convites', v_n_novos, 'trocas', v_n_trocas,
                            'cancelamentos', v_n_cancel, 'mantidos_troca_empresa', v_n_mant);
end $fn$;

revoke execute on function public.prog_concluir(uuid, integer, integer) from public, anon;
grant execute on function public.prog_concluir(uuid, integer, integer) to authenticated;
