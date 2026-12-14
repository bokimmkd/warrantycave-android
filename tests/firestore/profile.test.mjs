// Run from the repo root with npm ci --prefix tests/firestore, then
// firebase emulators:exec --only firestore --project demo-wc-profile "npm test --prefix tests/firestore"
import { readFile } from 'node:fs/promises';
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { assertFails, initializeTestEnvironment } from '@firebase/rules-unit-testing';
import {
  collection, deleteDoc, deleteField, doc, getDoc, getDocs, orderBy, query,
  runTransaction, serverTimestamp, setDoc, setLogLevel, updateDoc
} from 'firebase/firestore';

const host = process.env.FIRESTORE_EMULATOR_HOST;
assert.match(host ?? '', /^(127\.0\.0\.1|localhost):\d+$/);
setLogLevel('error');
let env, db, other, guest;
const profile = {
  firstName: 'Test', lastName: 'User', phone: '', defaultCurrency: 'EUR',
  languageCode: 'mk', referralCode: 'SAMPLE', pendingReferralCode: 'SAMPLE2',
  updatedAt: serverTimestamp(), categories: [{ id: 'test', name: 'Camera' }]
};
const reserved = [
  'plan', 'planExpiresAt', 'smartScanCredits', 'promotionalBasicUntil', 'referralPlusUntil',
  'entitlementSource', 'referralRewardCount', 'lastReferralRewardedAt',
  'referralInviterUid', 'referralRewardedAt', 'referralStatus', 'playProductId',
  'playPurchaseTokenHash', 'playSubscriptionState', 'playAutoRenewing', 'unknownServerField'
];
before(async () => {
  env = await initializeTestEnvironment({
    projectId: 'demo-wc-profile',
    firestore: { host: host.split(':')[0], port: Number(host.split(':')[1]),
      rules: await readFile(new URL('../../firestore.rules', import.meta.url), 'utf8') }
  });
  await env.clearFirestore();
  db = env.authenticatedContext('member').firestore();
  other = env.authenticatedContext('other').firestore();
  guest = env.unauthenticatedContext().firestore();
  await env.withSecurityRulesDisabled(async ctx => {
    await setDoc(doc(ctx.firestore(), 'users/member'), {
      plan: 'plus', smartScanCredits: 3, planExpiresAt: new Date('2030-01-01'),
      referralStatus: 'registered', firstName: 'Original'
    });
  });
});
after(async () => env?.cleanup());

for (const key of reserved) {
  test('server-only on profile creation: ' + key, async () => {
    await assertFails(setDoc(doc(other, 'users/other'), {...profile, [key]: 1}));
  });
  test('server-only on profile update: ' + key, async () => {
    await assertFails(updateDoc(doc(db, 'users/member'), {firstName: 'Changed', [key]: 1}));
  });
}
test('replacing a paid profile or dropping a server field is denied', async () => {
  const ref = doc(db, 'users/member');
  await assertFails(setDoc(ref, profile));
  await assertFails(updateDoc(ref, {smartScanCredits: deleteField()}));
  assert.equal((await getDoc(ref)).data().firstName, 'Original');
});
test('mobile bootstrap, profile merge and categories preserve paid fields', async () => {
  for (const [client, id] of [[db,'member'], [other,'other']]) {
    const ref = doc(client, 'users/' + id);
    await runTransaction(client, async tx => {
      await tx.get(ref);
      tx.set(ref, profile, {merge:true});
    });
    await updateDoc(ref, {languageCode:'it', categories:[]});
    const saved = (await getDoc(ref)).data();
    assert.equal(saved.languageCode, 'it');
    assert.equal(saved.firstName, 'Test');
    if (id === 'member') {
      assert.equal(saved.plan, 'plus');
      assert.equal(saved.smartScanCredits, 3);
    }
  }
});
for (const [who, client] of [['guest', () => guest], ['other account', () => other]]) {
  test(who + ' cannot access another profile or items', async () => {
    for (const path of ['users/member', 'users/member/items/entry']) {
      const ref = doc(client(), path);
      await assertFails(getDoc(ref));
      await assertFails(setDoc(ref, {firstName:'Name'}, {merge:true}));
      await assertFails(deleteDoc(ref));
    }
    await assertFails(getDocs(collection(client(), 'users/member/items')));
  });
}
test('mobile warranty upload, list, sync revision, photo update and deletion', async () => {
  const ref = doc(db, 'users/member/items/entry');
  await setDoc(ref, {createdAt:serverTimestamp(), receiptPhotos:['photo1']});
  await runTransaction(db, async tx => {
    assert.equal((await tx.get(ref)).exists(), true);
    tx.update(ref, {syncRevision:'revision', receiptPhotos:['photo2']});
  });
  const list = await getDocs(query(ref.parent, orderBy('createdAt','desc')));
  assert.deepEqual(list.docs[0].data().receiptPhotos, ['photo2']);
  await deleteDoc(ref);
  assert.equal((await getDoc(ref)).exists(), false);
});
test('no nested wildcard or direct access to backend collections', async () => {
  for (const name of ['users/member/private', 'founderCodes', 'playPurchaseTokens',
      'referralCodes', 'referralRewards', 'referralLocks', 'transactionalEmail']) {
    const ref = doc(db, name + '/sample');
    await assertFails(getDoc(ref));
    await assertFails(setDoc(ref, {value:true}));
  }
});
test('existing account deletion flow works, recreation still respects profile fields', async () => {
  const ref = doc(db, 'users/member');
  await deleteDoc(ref);
  await assertFails(setDoc(ref, {plan:'plus'}));
  await setDoc(ref, profile);
});
