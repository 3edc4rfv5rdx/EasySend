import 'package:easysend/file_helpers.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('df output: the number under the header', () {
    expect(parseFreeBytesOutput('   Avail\n15367475200\n'), 15367475200);
  });

  test('PowerShell output: a bare number with CRLF', () {
    expect(parseFreeBytesOutput('15367475200\r\n'), 15367475200);
  });

  test('nothing usable gives null', () {
    expect(parseFreeBytesOutput(''), isNull);
    expect(parseFreeBytesOutput('Avail\n'), isNull);
    expect(parseFreeBytesOutput('-1\n'), isNull);
  });
}
