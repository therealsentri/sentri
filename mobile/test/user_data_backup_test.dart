import 'package:flutter_test/flutter_test.dart';
import 'package:sentri/core/storage/key_value_store.dart';
import 'package:sentri/core/user_data_backup.dart';

import 'helpers.dart';

void main() {
  test('a reinstall restores exercise, awards and settings from the encrypted backup', () async {
    // Phone before the reinstall: these are the keys that used to be lost.
    final oldPhone = MemoryKeyValueStore();
    await oldPhone.write('exercise.history.v1', '[{"mode":"walk"}]');
    await oldPhone.write('awards.v1', '{"steps":10000}');
    await oldPhone.write('chat.themes.v1', '{"c1":"neon"}');
    await oldPhone.write('profile.avatar.icon.v1', '7');
    final api = FakeApi();
    await UserDataBackup(store: oldPhone, api: api).sync();
    expect(api.cloudData['exercise.history.v1'], '[{"mode":"walk"}]');

    // New install: same number, empty phone storage.
    final newPhone = MemoryKeyValueStore();
    await UserDataBackup(store: newPhone, api: api).sync();
    expect(await newPhone.read('exercise.history.v1'), '[{"mode":"walk"}]');
    expect(await newPhone.read('awards.v1'), '{"steps":10000}');
    expect(await newPhone.read('chat.themes.v1'), '{"c1":"neon"}');
    expect(await newPhone.read('profile.avatar.icon.v1'), '7');
  });

  test('session and PIN secrets are never uploaded or restored', () async {
    final phone = MemoryKeyValueStore();
    await phone.write('session.access_token', 'secret-token');
    await phone.write('device.keys.v1', 'private-key');
    await phone.write('pins.vault.v1', 'pin-verifier');
    await phone.write('exercise.history.v1', 'safe');
    final api = FakeApi();
    await UserDataBackup(store: phone, api: api).sync();
    expect(api.cloudData.containsKey('session.access_token'), isFalse);
    expect(api.cloudData.containsKey('device.keys.v1'), isFalse);
    expect(api.cloudData.containsKey('pins.vault.v1'), isFalse);
    expect(api.cloudData['exercise.history.v1'], 'safe');
  });

  test('local data wins over an older server copy and is still uploaded', () async {
    final api = FakeApi();
    api.cloudData['exercise.history.v1'] = 'old-server-copy';
    final phone = MemoryKeyValueStore();
    await phone.write('exercise.history.v1', 'new-phone-copy');
    await UserDataBackup(store: phone, api: api).sync();
    expect(await phone.read('exercise.history.v1'), 'new-phone-copy');
    expect(api.cloudData['exercise.history.v1'], 'new-phone-copy');
  });
}
