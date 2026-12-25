import 'package:easysend/desktop_helpers.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  String exec(String path) => linuxAutostartEntry(
    path,
  ).split('\n').firstWhere((line) => line.startsWith('Exec='));

  test('the login entry starts the program hidden', () {
    expect(
      exec('/opt/Easy Send/easysend'),
      'Exec="/opt/Easy Send/easysend" --hidden',
    );
  });

  test('characters the desktop entry reserves are escaped', () {
    expect(exec(r'/a$b'), r'Exec="/a\\$b" --hidden');
    expect(exec('/100%'), 'Exec="/100%%" --hidden');
  });
}
