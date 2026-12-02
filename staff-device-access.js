function createStaffDeviceAccess(sb) {
  const policies = [
    ['none', '제한 없음'], ['pc', '등록 PC 1대'],
    ['mobile', '등록 모바일 1대'], ['either', 'PC·모바일 중 등록 기기 1대'],
    ['both', '등록 PC 1대 + 모바일 1대']
  ];
  async function rpc(name, params) {
    const {data,error} = await sb.rpc(name, params);
    if (error) throw error;
    return data;
  }
  function proof(account, create) {
    const key = 'staff-portal-device-v397:' + account;
    try {
      let value = localStorage.getItem(key);
      if (!/^[0-9a-f]{64}$/.test(value || '')) {
        if (!create) return null;
        value = Array.from(crypto.getRandomValues(new Uint8Array(32)),
          b => b.toString(16).padStart(2, '0')).join('');
        localStorage.setItem(key, value);
        if (localStorage.getItem(key) !== value) return null;
      }
      return value;
    } catch {
      return null;
    }
  }
  function browser() {
    const ua = navigator.userAgent;
    const mobile = /Android|iPhone|iPad|iPod|Mobile/i.test(ua)
      || (/Macintosh/.test(ua) && navigator.maxTouchPoints > 1);
    const name = /Edg(?:A|iOS)?\//.test(ua) ? 'Edge'
      : /Chrome\/|CriOS\//.test(ua) ? 'Chrome'
      : /Firefox\/|FxiOS\//.test(ua) ? 'Firefox' : /Safari\//.test(ua) ? 'Safari' : '브라우저';
    return {kind: mobile ? 'mobile' : 'pc', label: (mobile ? '모바일' : 'PC') + ' · ' + name};
  }
  async function entry(session, request = false, label) {
    const client = browser();
    const token = proof(session.user.id, request);
    if (request && !token) throw new Error('브라우저에 등록 정보를 저장할 수 없습니다. 일반 창에서 다시 시도해 주세요.');
    return rpc('staff_device_entry_v397', {
      p_proof: token, p_kind: client.kind, p_label: label || client.label, p_request: request
    });
  }
  function element(tag, text) {
    const node = document.createElement(tag);
    node.textContent = text;
    return node;
  }
  function button(label, handler) {
    const node = element('button', label);
    node.type = 'button';
    node.onclick = handler;
    return node;
  }
  function panel(root, action) {
    const messages = {
      pending: '기기 등록 승인 대기 중입니다. 승인 후 다시 확인해 주세요.',
      wrong_kind: '이 계정에 허용된 기기 종류를 관리자에게 확인해 주세요.',
      queue_full: '대기 중인 요청이 많습니다. 관리자에게 문의해 주세요.',
      denied: '등록 상태를 확인할 수 없습니다. 다시 로그인하거나 관리자에게 문의해 주세요.',
      unregistered: '이 브라우저는 등록되지 않았습니다. 업무에 사용할 브라우저에서 요청해 주세요.'
    };
    const label = element('input', '');
    label.placeholder = '기기 이름 (예: 사무실 PC)';
    label.setAttribute('aria-label', '기기 이름');
    label.maxLength = 80;
    const message = element('p', '');
    message.setAttribute('aria-live', 'polite');
    const controls = element('div', '');
    root.replaceChildren(message, controls);
    return function render(status) {
      message.textContent = messages[status] || messages.denied;
      const run = async (request, node) => {
        node.disabled = true;
        try { await action(request, label.value.trim(), render); }
        catch (error) { message.textContent = error?.message || '기기 등록을 확인하지 못했습니다.'; }
        finally { node.disabled = false; }
      };
      const retry = button('승인 상태 다시 확인', () => run(false, retry));
      controls.replaceChildren(retry);
      if (status === 'unregistered') {
        const register = button('이 브라우저 등록 요청', () => run(true, register));
        controls.append(label, register);
      }
    };
  }
  async function adminPanel(root, user, self) {
    const name = 'staff_device_admin_v397';
    const call = (action, policy = null, device = null) => rpc(name, {
      p_user: user, p_action: action, p_policy: policy, p_device: device
    });
    const message = element('p', '접속 기기 정책을 불러오는 중…');
    message.setAttribute('aria-live', 'polite');
    const controls = element('div', '');
    controls.dataset.staffDeviceControls = '';
    const entries = element('ul', '');
    root.replaceChildren(element('h4', '접속 기기 관리'), message, controls, entries);
    function render(state) {
      const select = element('select', '');
      select.setAttribute('aria-label', '접속 기기 정책');
      policies.forEach(([value, label]) => {
        const option = element('option', label);
        option.value = value;
        select.append(option);
      });
      select.value = state.policy;
      select.disabled = self;
      const change = (label, action, policy, device, question) => button(label, async () => {
        if (question && !confirm(question)) return;
        const widgets = [...root.querySelectorAll('button, select')];
        widgets.forEach(el => {el.disabled = true;});
        try { render(await call(action, policy, device)); }
        catch (error) { message.textContent = error?.message || '기기 정책 변경에 실패했습니다.'; }
        finally { widgets.forEach(el => {el.disabled = false;}); }
      });
      const save = button('접속 정책 저장', () => {
        if (select.value === state.policy) return;
        change('', 'policy', select.value, null, '정책을 바꾸면 기존 등록과 대기 요청이 모두 해제됩니다. 변경할까요?').click();
      });
      controls.replaceChildren(select);
      if (!self) controls.append(save);
      message.textContent = self ? '내 계정의 접속 정책은 다른 관리자가 변경할 수 있습니다.'
        : state.devices.length ? '' : '등록되거나 승인 대기 중인 기기가 없습니다.';
      entries.replaceChildren();
      for (const device of state.devices) {
        const status = device.approved_at ? '등록 완료' : '승인 대기';
        const time = device.last_seen ? ' · 최근 확인 ' + new Date(device.last_seen).toLocaleString('ko-KR') : '';
        const li = element('li', (device.kind === 'pc' ? 'PC' : '모바일') + ' · ' + (device.label.startsWith(device.kind === 'pc' ? 'PC · ' : '모바일 · ') ? device.label.split(' · ').slice(1).join(' · ') : device.label) + ' · ' + status + time + ' ');
        if (!self && !device.approved_at) {
          const occupied = state.devices.some(other => other.approved_at
            && (state.policy !== 'both' || other.kind === device.kind));
          li.append(occupied
            ? change('기기 교체', 'replace', null, device.id, '기존 기기의 접근을 해제하고 이 기기를 등록할까요?')
            : change('등록 승인', 'approve', null, device.id));
        }
        if (!self) li.append(change(device.approved_at ? '등록 해제' : '요청 삭제',
          'revoke', null, device.id, '이 기기 등록 또는 요청을 삭제할까요?'));
        entries.append(li);
      }
    }
    try { render(await call('read')); }
    catch (error) { message.textContent = error?.message || '기기 정책을 불러오지 못했습니다.'; }
  }
  return {entry, panel, adminPanel, check: () => rpc('staff_device_access_v397')};
}
