import {test} from 'node:test';
import assert from 'node:assert/strict';
import {authPage} from '../src/render.js';
import {authSupportEndpoint} from '../src/auth-support.js';

test('login shows one password recovery link after password and before submit', () => {
  for (const options of [{}, {error:'Email or password is incorrect.'}, {returnTo:'/apply/123'}, {turnstileSiteKey:'fixture'}]) {
    const html=authPage({mode:'login', ...options});
    const link='<a class="auth-forgot-password" href="/forgot-password">Forgot password?</a>';
    assert.equal(html.split(link).length, 2);
    assert.ok(html.indexOf('id="password"') < html.indexOf(link));
    assert.ok(html.indexOf(link) < html.indexOf('<button type="submit">'));
  }
});

test('signup does not display the login-only recovery link', () => {
  assert.doesNotMatch(authPage({mode:'signup'}), /href="\/forgot-password"/);
});

test('password recovery destination renders without an authenticated session', async () => {
  const origin='https://veeays.test';
  const response=await authSupportEndpoint(new Request(origin+'/forgot-password'), {}, origin, {});
  assert.equal(response.status, 200);
  assert.equal(response.headers.get('cache-control'), 'no-store');
  const html=await response.text();
  assert.match(html, /action="\/forgot-password"/);
  assert.match(html, /Send reset link/);
  assert.match(html, /href="\/login"/);
});
