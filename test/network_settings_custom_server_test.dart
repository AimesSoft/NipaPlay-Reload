import 'package:flutter_test/flutter_test.dart';
import 'package:nipaplay/utils/network_settings.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  // Switching to an official server used to delete the custom address, so
  // it could not be picked again (#252).
  test('an official server keeps the custom server for later', () async {
    SharedPreferences.setMockInitialValues({});
    const custom = 'https://danmu.example.org';
    await NetworkSettings.setDandanplayServer(custom);
    await NetworkSettings.setDandanplayServer(NetworkSettings.hongKongServer);

    expect(await NetworkSettings.getDandanplayServerMode(),
        DandanplayServerMode.hongKong);
    expect(await NetworkSettings.getDandanplayServer(),
        NetworkSettings.hongKongServer);
    expect(await NetworkSettings.getCustomServer(), custom);

    await NetworkSettings.setDandanplayServer(
        await NetworkSettings.getCustomServer());
    expect(await NetworkSettings.getDandanplayServerMode(),
        DandanplayServerMode.custom);
    expect(await NetworkSettings.getDandanplayServer(), custom);
  });

  test('clearing the custom server still forgets it', () async {
    SharedPreferences.setMockInitialValues({});
    await NetworkSettings.setDandanplayServer('https://danmu.example.org');
    await NetworkSettings.setDandanplayServer(NetworkSettings.chinaServer);
    await NetworkSettings.clearCustomServer();
    expect(await NetworkSettings.getCustomServer(), '');
  });
}
