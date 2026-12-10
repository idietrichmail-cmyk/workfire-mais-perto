-- Programação de Instrutores v2.06 (10/12/2026): rodar na ordem. Parte 1, 2 e 3 já aplicadas no projeto tnkhfkyluftxvwozpbdq.
-- Programação de Instrutores (v2.06) — parte 1: estrutura, status "Em programação" e funções auxiliares

-- 1) Novo status "Em programação" nas 4 vagas de instrutor da turma
alter table public.turmas drop constraint if exists turmas_agenda_instrutor1_check;
alter table public.turmas drop constraint if exists turmas_agenda_instrutor2_check;
alter table public.turmas drop constraint if exists turmas_agenda_instrutor3_check;
alter table public.turmas drop constraint if exists turmas_agenda_instrutor4_check;
alter table public.turmas add constraint turmas_agenda_instrutor1_check check (agenda_instrutor1 = any (array['A agendar','Agendado','Aguardando confirmação','Não aplicável','Em programação']));
alter table public.turmas add constraint turmas_agenda_instrutor2_check check (agenda_instrutor2 = any (array['A agendar','Agendado','Aguardando confirmação','Não aplicável','Em programação']));
alter table public.turmas add constraint turmas_agenda_instrutor3_check check (agenda_instrutor3 = any (array['A agendar','Agendado','Aguardando confirmação','Não aplicável','Em programação']));
alter table public.turmas add constraint turmas_agenda_instrutor4_check check (agenda_instrutor4 = any (array['A agendar','Agendado','Aguardando confirmação','Não aplicável','Em programação']));

-- 2) Tabelas
create table if not exists public.programacao_instrutores_mes (
  id uuid primary key default gen_random_uuid(),
  centro_treinamento_id uuid not null references public.centros_treinamento(id),
  mes integer not null check (mes between 1 and 12),
  ano integer not null,
  concluida_em timestamptz not null default now(),
  concluida_por uuid references public.usuarios_sistema(id),
  resumo jsonb,
  unique (centro_treinamento_id, mes, ano)
);
alter table public.programacao_instrutores_mes enable row level security;

create table if not exists public.programacao_instrutores_trocas (
  id uuid primary key default gen_random_uuid(),
  turma_id uuid not null references public.turmas(id) on delete cascade,
  posicao integer not null check (posicao between 1 and 4),
  instrutor_atual_id uuid references public.instrutores(id) on delete cascade,
  instrutor_novo_id uuid references public.instrutores(id) on delete cascade,
  criado_por uuid references public.usuarios_sistema(id),
  criado_em timestamptz not null default now(),
  unique (turma_id, posicao)
);
alter table public.programacao_instrutores_trocas enable row level security;
create index if not exists idx_prog_trocas_atual on public.programacao_instrutores_trocas (instrutor_atual_id);

-- 3) Permissão do módulo
create or replace function public.prog_pode(p_uid uuid, p_acao text)
returns boolean language sql stable security definer set search_path to 'public' as $fn$
  select coalesce(is_admin_sistema(p_uid), false) or exists (
    select 1 from permissoes p join usuarios_sistema us on us.id = p.usuario_id
     where us.user_id = p_uid and us.status = 'Ativo' and p.modulo = 'programacao_instrutores'
       and ((p_acao = 'select' and p.pode_consultar) or (p_acao = 'update' and p.pode_alterar)));
$fn$;

create policy prog_mes_select on public.programacao_instrutores_mes for select to authenticated
  using ((select public.prog_pode((select auth.uid()), 'select')));
create policy prog_trocas_select on public.programacao_instrutores_trocas for select to authenticated
  using ((select public.prog_pode((select auth.uid()), 'select')));

-- 4) O status da turma não muda por causa de uma vaga "Em programação" quando a turma já tem instrutor agendado
create or replace function public.calcular_status_agendamento_turma()
returns trigger language plpgsql set search_path to 'public','extensions','pg_temp' as $fn$
declare
  ok text[] := array['Agendado','Não aplicável'];
  a1 text := coalesce(NEW.agenda_instrutor1,'A agendar');
  a2 text := coalesce(NEW.agenda_instrutor2,'A agendar');
  a3 text := coalesce(NEW.agenda_instrutor3, case when NEW.instrutor3_id is null then 'Não aplicável' else 'A agendar' end);
  a4 text := coalesce(NEW.agenda_instrutor4, case when NEW.instrutor4_id is null then 'Não aplicável' else 'A agendar' end);
  v_ja boolean;
begin
  v_ja := 'Agendado' = any(array[a1,a2,a3,a4]);
  -- "Em programação" ainda não foi enviada ao instrutor: se já há instrutor agendado na turma, não pesa; senão conta como "A agendar".
  if a1 = 'Em programação' then a1 := case when v_ja then 'Não aplicável' else 'A agendar' end; end if;
  if a2 = 'Em programação' then a2 := case when v_ja then 'Não aplicável' else 'A agendar' end; end if;
  if a3 = 'Em programação' then a3 := case when v_ja then 'Não aplicável' else 'A agendar' end; end if;
  if a4 = 'Em programação' then a4 := case when v_ja then 'Não aplicável' else 'A agendar' end; end if;

  if NEW.agenda_ct = 'Aguardando confirmação'
     or a1 = 'Aguardando confirmação' or a2 = 'Aguardando confirmação'
     or a3 = 'Aguardando confirmação' or a4 = 'Aguardando confirmação' then
    NEW.status_agendamento := 'Aguardando confirmação';
  elsif coalesce(NEW.agenda_ct,'A agendar') = any(ok)
     and a1 = any(ok) and a2 = any(ok) and a3 = any(ok) and a4 = any(ok)
     and ('Agendado' in (NEW.agenda_ct, a1, a2, a3, a4)) then
    NEW.status_agendamento := 'Agendado';
  else
    NEW.status_agendamento := 'Não agendado';
  end if;
  return NEW;
end $fn$;

-- 5) A confirmação do CT / solicitação das telas atuais não envia vagas ainda "Em programação"
create or replace function public.solicitar_confirmacao_turma(p_turma_id uuid, p_datas jsonb)
returns table(papel text, id_instrutor uuid, id_agendamento uuid)
language plpgsql security definer set search_path to 'public' as $fn$
declare
  v_turma turmas;
  v_agendamento_id uuid;
  v_papel text;
  v_instrutor uuid;
  v_agenda text;
  v_ja_confirmado boolean;
begin
  if not (is_admin_sistema(auth.uid()) or pode_acessar_tabela(auth.uid(), 'turmas', 'update')) then
    raise exception 'Sem permissão para solicitar confirmação de turmas.';
  end if;

  if jsonb_typeof(p_datas) is distinct from 'array' or jsonb_array_length(p_datas) = 0 then
    raise exception 'p_datas precisa ser um array JSON de datas (ex: ["2026-10-10","2026-10-11"]).';
  end if;

  select * into v_turma from turmas where id = p_turma_id;
  if v_turma.id is null then
    raise exception 'Turma não encontrada.';
  end if;

  if exists (select 1 from tipos_treinamento tt
              where tt.id = v_turma.tipo_treinamento_id and tt.somente_locacao_espaco) then
    return;
  end if;

  if v_turma.instrutor1_id is null and v_turma.instrutor2_id is null
     and v_turma.instrutor3_id is null and v_turma.instrutor4_id is null then
    raise exception 'Esta turma não tem instrutor atribuído.';
  end if;

  foreach v_papel in array array['instrutor1', 'instrutor2', 'instrutor3', 'instrutor4'] loop
    v_instrutor := case v_papel
      when 'instrutor1' then v_turma.instrutor1_id
      when 'instrutor2' then v_turma.instrutor2_id
      when 'instrutor3' then v_turma.instrutor3_id
      else v_turma.instrutor4_id end;
    v_agenda := case v_papel
      when 'instrutor1' then v_turma.agenda_instrutor1
      when 'instrutor2' then v_turma.agenda_instrutor2
      when 'instrutor3' then v_turma.agenda_instrutor3
      else v_turma.agenda_instrutor4 end;
    continue when v_instrutor is null;
    -- vaga ainda em programação mensal: só é enviada quando a programação do mês for concluída
    continue when v_agenda = 'Em programação';

    select a.id into v_agendamento_id from agendamentos a
     where a.turma_id = p_turma_id and a.instrutor_id = v_instrutor limit 1;

    v_ja_confirmado := false;
    if v_agendamento_id is not null then
      select not exists (
        select 1 from jsonb_array_elements_text(p_datas) d
         where coalesce((select a.datas_status -> d.value ->> 'status' from agendamentos a where a.id = v_agendamento_id),
                        'pendente') is distinct from 'confirmado'
      ) into v_ja_confirmado;
    end if;

    if v_ja_confirmado then
      execute format('update turmas set agenda_%s = %L where id = %L', v_papel, 'Agendado', p_turma_id);
      continue;
    end if;

    if v_agendamento_id is null then
      insert into agendamentos (instrutor_id, turma_id, datas, horario, status, tipo_treinamento_id, centro_treinamento_id)
      values (v_instrutor, p_turma_id, p_datas, v_turma.horario, 'Aguardando', v_turma.tipo_treinamento_id, v_turma.centro_treinamento_id)
      returning id into v_agendamento_id;
    else
      update agendamentos set datas = p_datas, datas_status = '{}'::jsonb, status = 'Aguardando'
       where id = v_agendamento_id;
    end if;

    execute format('update turmas set agenda_%s = %L where id = %L', v_papel, 'Aguardando confirmação', p_turma_id);

    papel := v_papel;
    id_instrutor := v_instrutor;
    id_agendamento := v_agendamento_id;
    return next;
  end loop;
end;
$fn$;

-- 6) Auxiliares da programação
create or replace function public._prog_dia_ok(p_instr uuid, p_turma turmas, p_dia date)
returns boolean language plpgsql stable security definer set search_path to 'public','pg_temp' as $fn$
declare
  v_st text; v_ds text := p_dia::text; v_na_turma boolean; v_ocup boolean; v_fora boolean; v_rel boolean;
begin
  select dias_status ->> v_ds into v_st from instrutores where id = p_instr;
  v_na_turma := p_instr in (p_turma.instrutor1_id, p_turma.instrutor2_id, p_turma.instrutor3_id, p_turma.instrutor4_id);

  select exists (
    select 1 from turmas x
     where x.id <> p_turma.id and x.status <> 'Cancelada' and x.data_inicio is not null
       and p_dia between x.data_inicio and coalesce(x.data_fim, x.data_inicio)
       and (p_turma.grupo_id is null or x.grupo_id is distinct from p_turma.grupo_id)
       and exists (
         select 1 from generate_series(1,4) k
          where (case k when 1 then x.instrutor1_id when 2 then x.instrutor2_id when 3 then x.instrutor3_id else x.instrutor4_id end) = p_instr
            and not exists (select 1 from programacao_instrutores_trocas tr
                             where tr.turma_id = x.id and tr.posicao = k and tr.instrutor_atual_id = p_instr))
  ) into v_ocup;

  select exists (select 1 from agendamentos a where a.instrutor_id = p_instr and a.turma_id is null and coalesce(a.datas,'[]'::jsonb) ? v_ds) into v_fora;

  select exists (
    select 1 from programacao_instrutores_trocas tr join turmas x on x.id = tr.turma_id
     where tr.instrutor_atual_id = p_instr and x.id <> p_turma.id
       and p_dia between x.data_inicio and coalesce(x.data_fim, x.data_inicio)
  ) into v_rel;

  return not v_ocup and not v_fora and (
       v_st = 'disponivel'
    or v_na_turma
    or (v_rel and v_st in ('agendado','aguardando','pre_agendamento')));
end $fn$;

create or replace function public._prog_turma_ok(p_instr uuid, p_turma turmas)
returns boolean language plpgsql stable security definer set search_path to 'public','pg_temp' as $fn$
declare d date;
begin
  if p_turma.data_inicio is null then return false; end if;
  for d in select g::date from generate_series(p_turma.data_inicio::timestamp, coalesce(p_turma.data_fim, p_turma.data_inicio)::timestamp, interval '1 day') g loop
    if not _prog_dia_ok(p_instr, p_turma, d) then return false; end if;
  end loop;
  return true;
end $fn$;

create or replace function public._prog_slot(p_t turmas, p_pos integer)
returns uuid language sql immutable set search_path to 'public','pg_temp' as $fn$
  select case p_pos when 1 then p_t.instrutor1_id when 2 then p_t.instrutor2_id when 3 then p_t.instrutor3_id else p_t.instrutor4_id end
$fn$;

create or replace function public._prog_agenda_slot(p_t turmas, p_pos integer)
returns text language sql immutable set search_path to 'public','pg_temp' as $fn$
  select case p_pos when 1 then p_t.agenda_instrutor1 when 2 then p_t.agenda_instrutor2 when 3 then p_t.agenda_instrutor3 else p_t.agenda_instrutor4 end
$fn$;

-- permissões de execução: somente usuários autenticados
revoke execute on function public.prog_pode(uuid, text) from public, anon;
revoke execute on function public._prog_dia_ok(uuid, turmas, date) from public, anon, authenticated;
revoke execute on function public._prog_turma_ok(uuid, turmas) from public, anon, authenticated;
grant execute on function public.prog_pode(uuid, text) to authenticated;
-- Programação de Instrutores (v2.06) — parte 2: candidatos, escolha (rascunho), listagem e situação

create or replace function public.prog_candidatos(p_turma uuid, p_mes integer, p_ano integer)
returns table(instrutor_id uuid, nome text, apto boolean, do_centro boolean, atual boolean, bandeira boolean, estrela boolean, ordem integer)
language plpgsql stable security definer set search_path to 'public','pg_temp' as $fn$
declare
  v_t turmas; v_ini date := make_date(p_ano, p_mes, 1); v_set turmas[]; v_cat uuid;
  i record; v_ok boolean; v_band boolean; v_estr boolean; v_atual boolean; x turmas;
begin
  if not prog_pode(auth.uid(), 'select') then raise exception 'Sem permissão para consultar a programação de instrutores.'; end if;
  select * into v_t from turmas where id = p_turma;
  if v_t.id is null then raise exception 'Turma não encontrada.'; end if;
  select categoria_treinamento_id into v_cat from tipos_treinamento where id = v_t.tipo_treinamento_id;

  select coalesce(array_agg(t order by t.data_inicio), '{}'::turmas[]) into v_set
    from turmas t
   where t.orcamento_id = v_t.orcamento_id and t.status not in ('Cancelada','Concluida','Concluída')
     and t.data_inicio >= v_ini
     and not coalesce((select tt.somente_locacao_espaco from tipos_treinamento tt where tt.id = t.tipo_treinamento_id), false);

  for i in select * from instrutores where status = 'Ativo' loop
    v_atual := i.id in (v_t.instrutor1_id, v_t.instrutor2_id, v_t.instrutor3_id, v_t.instrutor4_id);
    v_ok := _prog_turma_ok(i.id, v_t);
    continue when not v_ok and not v_atual;
    v_band := v_ok;
    if v_band then
      foreach x in array v_set loop
        if x.id <> v_t.id and not _prog_turma_ok(i.id, x) then v_band := false; exit; end if;
      end loop;
    end if;
    v_estr := v_band and exists (
      select 1 from turmas y
       where y.orcamento_id = v_t.orcamento_id and y.id <> v_t.id and y.status <> 'Cancelada'
         and y.data_inicio < v_t.data_inicio
         and i.id in (y.instrutor1_id, y.instrutor2_id, y.instrutor3_id, y.instrutor4_id));
    instrutor_id := i.id; nome := i.nome;
    apto := v_cat is null or exists (select 1 from instrutor_categorias ic where ic.instrutor_id = i.id and ic.categoria_treinamento_id = v_cat);
    do_centro := i.centro_treinamento_principal_id is not distinct from v_t.centro_treinamento_id;
    atual := v_atual; bandeira := v_band; estrela := v_estr;
    ordem := case when v_estr then 1 when v_band then 2 else 3 end;
    return next;
  end loop;
end $fn$;

create or replace function public.prog_escolher(p_turma uuid, p_posicao integer, p_instrutor uuid)
returns jsonb language plpgsql security definer set search_path to 'public','extensions','pg_temp' as $fn$
declare
  v_base turmas; v_t turmas; v_usuario uuid; v_alvos uuid[]; v_id uuid; v_atual uuid; v_ag text;
  v_estado text := 'em_programacao'; v_nome text;
begin
  if not prog_pode(auth.uid(), 'update') then raise exception 'Sem permissão para alterar a programação de instrutores.'; end if;
  if p_posicao is null or p_posicao not between 1 and 4 then raise exception 'Vaga de instrutor inválida.'; end if;
  select * into v_base from turmas where id = p_turma for update;
  if v_base.id is null then raise exception 'Turma não encontrada.'; end if;
  if v_base.status in ('Cancelada','Concluida','Concluída') then raise exception 'Turma % não pode ser alterada.', lower(v_base.status); end if;
  if exists (select 1 from tipos_treinamento tt where tt.id = v_base.tipo_treinamento_id and tt.somente_locacao_espaco) then
    raise exception 'Turma de locação de espaço não tem instrutor.';
  end if;
  if p_instrutor is not null then
    select nome into v_nome from instrutores where id = p_instrutor and status = 'Ativo';
    if v_nome is null then raise exception 'Instrutor inválido ou inativo.'; end if;
  end if;
  select id into v_usuario from usuarios_sistema where user_id = auth.uid();

  select coalesce(array_agg(t.id order by t.identificacao), '{}'::uuid[]) into v_alvos from turmas t
   where (t.id = p_turma or (v_base.grupo_id is not null and t.grupo_id = v_base.grupo_id))
     and t.status not in ('Cancelada','Concluida','Concluída');

  foreach v_id in array v_alvos loop
    select * into v_t from turmas where id = v_id for update;
    if exists (select 1 from programacao_instrutores_mes m
                where m.centro_treinamento_id = v_t.centro_treinamento_id
                  and m.mes = extract(month from v_t.data_inicio)::int and m.ano = extract(year from v_t.data_inicio)::int) then
      raise exception 'MES_CONCLUIDO: a programação deste mês já foi concluída. Use o Agendamento de Turmas para trocar instrutor.';
    end if;
    v_atual := _prog_slot(v_t, p_posicao);
    v_ag := coalesce(_prog_agenda_slot(v_t, p_posicao), '');

    if p_instrutor is not null then
      if _troca_pos_instrutor(v_t, p_instrutor) not in (0, p_posicao) then
        raise exception 'O instrutor % já está em outra vaga da turma %.', v_nome, v_t.identificacao;
      end if;
      if p_instrutor is distinct from v_atual and not _prog_turma_ok(p_instrutor, v_t) then
        raise exception 'O instrutor % não está disponível para a turma % (%).', v_nome, v_t.identificacao, to_char(v_t.data_inicio,'DD/MM/YYYY');
      end if;
    end if;

    if v_ag in ('Aguardando confirmação','Agendado') then
      if p_instrutor is not distinct from v_atual then
        delete from programacao_instrutores_trocas where turma_id = v_id and posicao = p_posicao;
        v_estado := 'mantido';
      else
        insert into programacao_instrutores_trocas (turma_id, posicao, instrutor_atual_id, instrutor_novo_id, criado_por)
          values (v_id, p_posicao, v_atual, p_instrutor, v_usuario)
          on conflict (turma_id, posicao) do update
            set instrutor_novo_id = excluded.instrutor_novo_id, criado_por = excluded.criado_por, criado_em = now();
        v_estado := case when p_instrutor is null then 'remocao_pendente' else 'troca_pendente' end;
      end if;
    else
      delete from programacao_instrutores_trocas where turma_id = v_id and posicao = p_posicao;
      execute format('update turmas set instrutor%s_id = %L, agenda_instrutor%s = %L where id = %L',
        p_posicao, p_instrutor, p_posicao,
        case when p_instrutor is null then (case when p_posicao = 1 then 'A agendar' else 'Não aplicável' end) else 'Em programação' end,
        v_id);
      v_estado := case when p_instrutor is null then 'vaga_vazia' else 'em_programacao' end;
    end if;
  end loop;
  return jsonb_build_object('estado', v_estado, 'turmas', to_jsonb(v_alvos));
end $fn$;

create or replace function public.prog_turmas(p_ct uuid, p_mes integer, p_ano integer, p_orcamento uuid default null)
returns jsonb language plpgsql stable security definer set search_path to 'public','pg_temp' as $fn$
declare v_ini date := make_date(p_ano, p_mes, 1); v_fim date := (make_date(p_ano, p_mes, 1) + interval '1 month - 1 day')::date; v_res jsonb;
begin
  if not prog_pode(auth.uid(), 'select') then raise exception 'Sem permissão para consultar a programação de instrutores.'; end if;
  select coalesce(jsonb_agg(x.j order by x.di, x.emp, x.ident), '[]'::jsonb) into v_res from (
    select t.data_inicio as di, coalesce(e.nome,'') as emp, coalesce(t.identificacao,'') as ident,
      jsonb_build_object(
        'id', t.id, 'identificacao', t.identificacao, 'data_inicio', t.data_inicio, 'data_fim', t.data_fim, 'horario', t.horario,
        'orcamento_id', t.orcamento_id, 'orcamento_numero', o.numero, 'empresa', e.nome, 'empresa_id', o.empresa_id,
        'tipo', tt.nome, 'grupo_id', t.grupo_id, 'centro_id', t.centro_treinamento_id, 'status', t.status, 'agenda_ct', t.agenda_ct,
        'mes_ref', case when t.data_inicio between v_ini and v_fim then 'selecionado' when t.data_inicio > v_fim then 'futuro' else 'anterior' end,
        'editavel', t.status not in ('Concluida','Concluída') and not exists (
            select 1 from programacao_instrutores_mes m where m.centro_treinamento_id = t.centro_treinamento_id
               and m.mes = extract(month from t.data_inicio)::int and m.ano = extract(year from t.data_inicio)::int),
        'n_orcamento', (select count(*) from turmas y where y.orcamento_id = t.orcamento_id and y.id <> t.id
                           and y.status not in ('Cancelada','Concluida','Concluída') and y.data_inicio >= v_ini),
        'slots', (select jsonb_agg(jsonb_build_object(
                    'pos', k, 'instrutor_id', _prog_slot(t, k),
                    'nome', (select i.nome from instrutores i where i.id = _prog_slot(t, k)),
                    'agenda', _prog_agenda_slot(t, k),
                    'troca', (select jsonb_build_object('novo_id', tr.instrutor_novo_id, 'novo_nome', (select i2.nome from instrutores i2 where i2.id = tr.instrutor_novo_id))
                                from programacao_instrutores_trocas tr where tr.turma_id = t.id and tr.posicao = k)
                  ) order by k) from generate_series(1,4) k)
      ) as j
    from turmas t
    join orcamentos o on o.id = t.orcamento_id
    left join empresas e on e.id = o.empresa_id
    left join tipos_treinamento tt on tt.id = t.tipo_treinamento_id
    where t.status <> 'Cancelada' and t.data_inicio is not null
      and not coalesce(tt.somente_locacao_espaco, false)
      and ( (p_orcamento is null and t.centro_treinamento_id = p_ct and t.data_inicio between v_ini and v_fim)
         or (p_orcamento is not null and t.orcamento_id = p_orcamento and t.data_inicio >= v_ini) )
  ) x;
  return v_res;
end $fn$;

create or replace function public.prog_status(p_ct uuid, p_mes integer, p_ano integer)
returns jsonb language plpgsql stable security definer set search_path to 'public','pg_temp' as $fn$
declare
  v_ini date := make_date(p_ano, p_mes, 1); v_fim date := (make_date(p_ano, p_mes, 1) + interval '1 month - 1 day')::date;
  v_total int; v_alt int; v_novos int; v_trocas int; v_aguard int; v_agend int; v_conc timestamptz;
begin
  if not (prog_pode(auth.uid(), 'select') or pode_acessar_tabela(auth.uid(), 'turmas', 'select')) then
    raise exception 'Sem permissão.';
  end if;
  with sc as (
    select t.id from turmas t left join tipos_treinamento tt on tt.id = t.tipo_treinamento_id
     where t.centro_treinamento_id = p_ct and t.data_inicio between v_ini and v_fim and t.status <> 'Cancelada'
       and not coalesce(tt.somente_locacao_espaco, false)
  ), sl as (
    select t.id as tid, k, _prog_slot(t, k) as inst, _prog_agenda_slot(t, k) as ag
      from turmas t join sc on sc.id = t.id cross join generate_series(1,4) k
  )
  select (select count(*) from sc),
         (select count(distinct tid) from (select tid from sl where ag = 'Em programação' and inst is not null
                union select turma_id from programacao_instrutores_trocas where turma_id in (select id from sc)) z),
         (select count(*) from sl where ag = 'Em programação' and inst is not null),
         (select count(*) from programacao_instrutores_trocas where turma_id in (select id from sc)),
         (select count(*) from sl where ag = 'Aguardando confirmação' and inst is not null),
         (select count(*) from sl where ag = 'Agendado' and inst is not null)
    into v_total, v_alt, v_novos, v_trocas, v_aguard, v_agend;
  select concluida_em into v_conc from programacao_instrutores_mes where centro_treinamento_id = p_ct and mes = p_mes and ano = p_ano;
  return jsonb_build_object('turmas', v_total, 'turmas_alteradas', v_alt, 'novos', v_novos, 'trocas', v_trocas,
    'aguardando', v_aguard, 'agendadas', v_agend, 'concluida', v_conc is not null, 'concluida_em', v_conc);
end $fn$;

revoke execute on function public.prog_candidatos(uuid, integer, integer) from public, anon;
revoke execute on function public.prog_escolher(uuid, integer, uuid) from public, anon;
revoke execute on function public.prog_turmas(uuid, integer, integer, uuid) from public, anon;
revoke execute on function public.prog_status(uuid, integer, integer) from public, anon;
grant execute on function public.prog_candidatos(uuid, integer, integer) to authenticated;
grant execute on function public.prog_escolher(uuid, integer, uuid) to authenticated;
grant execute on function public.prog_turmas(uuid, integer, integer, uuid) to authenticated;
grant execute on function public.prog_status(uuid, integer, integer) to authenticated;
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
