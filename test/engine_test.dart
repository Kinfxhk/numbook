import 'package:flutter_test/flutter_test.dart';
import 'package:tallynote/engine/dates.dart';
import 'package:tallynote/engine/engine.dart';
import 'package:tallynote/engine/evaluator.dart';
import 'package:tallynote/engine/parser.dart';
import 'package:tallynote/engine/units.dart';
import 'package:tallynote/engine/values.dart';

/// Golden cases mirrored from a real Soulver 4.0.4 run, plus Numi-only cases.
void main() {
  late SheetEngine engine;

  setUp(() {
    engine = SheetEngine(now: DateTime(2026, 10, 30, 9));
  });

  String? one(String line) => engine.evaluate([line]).first.display;

  test('arithmetic and precedence', () {
    expect(one('(2.5+7.5)*1.11/10-15^2'), '-223.89');
    expect(one('2+3*4'), '14');
    expect(one('2(3+4)'), '14');
  });

  test('units', () {
    expect(one('5 kg + 3 lb'), startsWith('6.3607'));
    expect(one('2 GB in MB'), '2,000 MB');
    expect(one('30 celsius in fahrenheit'), startsWith('86'));
    expect(one('100 Mbps in MB/s'), '12.5 MB/s');
    expect(one('180 lbs in kg'), startsWith('81.6466'));
  });

  test('percent', () {
    expect(one('5% of 200'), '10');
    expect(one('25% off 159.99 + 10% tax'), startsWith('131.99'));
    expect(one('20 is what % of 80'), '25%');
  });

  test('variables and aggregates', () {
    final r = engine.evaluate([
      'rent = 2500',
      'food = 400',
      'rent + food',
      'sum',
    ]);
    expect(r[2].display, '2,900');
    expect(r[3].display, '5,800');
  });

  test('money', () {
    final fx = SheetEngine(
      now: DateTime(2026, 10, 30, 9),
      rates: const {'USD': 1, 'HKD': 7.8, 'EUR': 0.92, 'JPY': 150},
    );
    expect(fx.evaluate([r'$20 in euro']).first.display, startsWith('€'));
    expect(fx.evaluate([r'100 USD in HKD']).first.display, startsWith(r'HK$'));
  });

  test('rule of three', () {
    expect(one('9 is to 16 as 27 is to what'), '48');
  });

  /// A conversion the reader asked for, in the words they actually type:
  /// arrows, and the Chinese forms. All of them must reach the same number.
  test('conversion words: arrows and Chinese', () {
    final fx = SheetEngine(
      now: DateTime(2026, 10, 30, 9),
      rates: const {'USD': 1, 'HKD': 7.8, 'CNY': 7.2, 'JPY': 150},
    );
    String? at(String line) => fx.evaluate([line]).first.display;
    const hkd = r'HK$39,000.00';
    for (final line in [
      '5000 usd to hkd',
      '5000 usd -> hkd',
      '5000 usd → hkd',
      '5000 usd => hkd',
      '5000 usd 兌 hkd',
      '5000 usd 換 hkd',
      '5000 usd 換成 hkd',
      '5000 usd 換算 hkd',
      '5000 usd 轉 hkd',
      '5000 usd 轉成 hkd',
      '5000 usd 换算 hkd',
      '5000 usd 转 hkd',
      '5000 USD -> HKD',
    ]) {
      expect(at(line), hkd, reason: line);
    }
    expect(at('5000 美元 兌 港幣'), hkd);
    expect(at('7200 cny -> usd'), r'$1,000.00');
    expect(at('1000 cny 兌 hkd'), r'HK$1,083.33');
    expect(at('150 jpy -> cny'), startsWith('¥'));
    expect(at('1000 hkd 轉成 jpy'), startsWith('¥'));
  });

  /// The other direction: a conversion word we cannot read leaves the line
  /// unanswered instead of printing the number that was in front of it.
  test('an unreadable conversion answers nothing', () {
    final fx = SheetEngine(
      now: DateTime(2026, 10, 30, 9),
      rates: const {'USD': 1, 'HKD': 7.8},
    );
    for (final line in [
      '5000 usd 兌 znx',
      '5000 usd 兌',
      '5000 usd 兌 33',
      '5000 usd -> zzz',
      '5000 usd 換成',
    ]) {
      final r = fx.evaluate([line]).first;
      expect(r.display, isNull, reason: line);
      expect(r.engineError, isFalse, reason: line);
    }
    // and the plain ones still answer
    expect(one('10% tax'), '10%');
  });

  test('conditional', () {
    expect(one('if 5 > 3 then 10 else 20'), '10');
  });

  test('dates', () {
    expect(one('today + 2 weeks'), '13 November 2026');
    expect(one('March 12 + 3 weeks 2 days'), '4 April 2027');
  });

  test('a line is named by its first word', () {
    final r = engine.evaluate([r'Tradeify: $5,038.50', 'tradeify * 2']);
    expect(r[1].display, r'$10,077.00');

    final zh = engine.evaluate(['午餐 120', '午餐 * 3']);
    expect(zh[1].display, '360');

    expect(SheetEngine.labelOf(r'Tradeify: $5,038.50'), 'tradeify');
    expect(SheetEngine.labelOf('午餐 120'), '午餐');
    expect(SheetEngine.labelOf('2000+3000'), isNull);
  });

  test('grand total sums every answer above, across sections', () {
    final r = engine.evaluate([
      '2000 + 3000',
      '100/2',
      '4300*2',
      '6+3x30+30',
      '合共',
    ]);
    expect(r[4].display, '13,776');

    final s2 = engine.evaluate(['# A', '100', '# B', '200', 'grand total']);
    expect(s2[4].display, '300');

    final s3 = engine.evaluate([r'$10', r'$20', '總共']);
    expect(s3[2].display, r'$30.00');
  });

  test('balance sheet: section subtotals then a grand total', () {
    final r = engine.evaluate([
      '# 資產',
      '現金 500000',
      '股票 300000',
      'sum',
      '# 負債',
      '貸款 -500000',
      '卡數 -20000',
      'sum',
      '合共',
    ]);
    expect(r[3].display, '800,000');
    expect(r[7].display, '-520,000');
    // leaves only: the two subtotals are not counted a second time
    expect(r[8].display, '280,000');
  });

  test('grand total groups by unit instead of faking one number', () {
    final r = engine.evaluate(['5 kg', '3 lb', '2 m', '總計']);
    expect(r[3].display, '6.36077711 kg, 2 m');
  });

  test('tagged subtotal', () {
    final r = engine.evaluate([
      '午餐 120 #food',
      '晚餐 280 #food',
      '車費 50 #transport',
      'total of #food',
    ]);
    expect(r[3].display, '400');
  });

  test('tagged totals exclude tagged summaries, even for forward references', () {
    final rows = engine.evaluate([
      'total of #food',
      '10 #food',
      '20 #food',
      'subtotal #food',
      'total of #food',
    ]);
    expect(rows.first.display, '30');
    expect(rows.last.display, '30');
  });

  test('missing rates never drop the money portion of a grand total', () {
    final fx = SheetEngine(rates: const {'USD': 1});
    final rows = fx.evaluate(['1 EUR', '2 EUR', 'sum', 'grand total']);
    expect(rows[2].display, '€3.00');
    expect(rows[3].display, '€3.00');
    final mixed = fx.evaluate(['1 EUR', '2 USD', '5', 'grand total']);
    expect(mixed.last.error, 'no rate');
    expect(mixed.last.display, isNull);
    fx.rates = const {'USD': 1, 'EUR': 0};
    expect(fx.evaluate(['1 EUR', '2 USD', 'sum']).last.error, 'no rate');
  });

  test('x as multiplication and trailing words', () {
    expect(one('4300 x 30%'), '1,290');
    expect(one(r'$500 x 3'), r'$1,500.00');
  });

  test('chinese operators', () {
    expect(one('30乘3'), '90');
    expect(one('30 乘 3'), '90');
    expect(one('10除以2'), '5');
    expect(one('5加3'), '8');
    expect(one('10減4'), '6');
    expect(one('含運費 30乘3'), '90');
    // spaced two-character forms, not only the glued token
    expect(one('10 除 以 2'), '5');
    expect(one('10除去2'), '5');
    expect(one('5 加 上 3'), '8');
    expect(one('10 減 去 4'), '6');
    expect(one('10 减 去 4'), '6');
    expect(one('10减4'), '6');
    expect(one('10减去4'), '6');
    expect(one('100 减去 30'), '70');
    expect(one('1100减30'), '1,070');
    expect(one('30 乘 以 3'), '90');
    expect(one('100加10%'), '110');
    expect(one('100減10%'), '90');
    expect(one('100除10%'), '1,000');
  });

  test('chinese percent wording and fullwidth glyphs', () {
    expect(one('5%的200'), '10');
    expect(one('200的5%'), '10');
    expect(one('百分之5'), '5%');
    expect(one('200的百分之5'), '10');
    expect(one('百分之5的200'), '10');
    expect(one('20是80的百分之幾'), '25%');
    expect(one('20係80嘅百分之几'), '25%');
    expect(one('5%的幾多是150'), '3,000');
    expect(one('百分之5的幾是150'), '3,000');
    expect(one(r'HK$200的5%'), r'HK$10.00');
    expect(one('５＋３'), '8');
    expect(one('（2＋3）＊4'), '20');
    expect(one('3。14'), '3.14');
    expect(one('1，000＋1'), '1,001');
    expect(one('租金＝2500'), '2,500');
    expect(one('午餐：120'), '120');
  });

  test('percent of money, unary minus, roots', () {
    expect(one(r'5% of $200'), r'$10.00');
    expect(one(r'100/10%'), '1,000');
    expect(one(r'$200 / 10%'), r'$2,000.00');
    expect(one('10% of 50%'), '5%');
    expect(one('10% / 2'), '0.05');
    expect(one('-10%'), '-10%');
    expect(one('100 + -10%'), '90');
    expect(one('2--3'), '5');
    // exponent binds tighter than unary minus, same as written maths
    expect(one('-2^2'), '-4');
    expect(one('2^-2'), '0.25');
    // multiply still binds before the "100 - 10%" sugar
    expect(one('100 - 10% * 2'), '99.8');
    expect(one('cbrt(-8)'), '-2');
    expect(one('root(8, 3)'), '2');
    expect(one('5 kg + 2 m'), isNull);
    expect(one('5 kg - 1 lb'), startsWith('4.546'));
    expect(one('today − 2 weeks'), '16 October 2026');
  });

  test('operator precedence, including the x sign with no spaces', () {
    expect(one('4+4x3+3'), '19');
    expect(one('6+3x30'), '96');
    expect(one('6+3x30*2'), '186');
    expect(one('2+3x4'), '14');
    expect(one('10-2x3'), '4');
    expect(one('6+3乘30'), '96');
    expect(one('(6+3)x30'), '270');
    expect(one('6+3*30'), '96');
  });

  test('functions in every form people type', () {
    expect(one('sin 30 deg'), '0.5');
    expect(one('sin30deg'), '0.5');
    expect(one('sin(pi/2)'), '1');
    expect(one('cos pi'), '-1');
    expect(one('sqrt16'), '4');
    expect(one('max(1, 9, 4)'), '9');
    expect(one('round(3.14159, 2)'), '3.14');
    expect(one('round 3.14159 2'), '3.14');
  });

  test('uppercase X is not a times sign', () {
    expect(one('4300 x 30%'), '1,290');
    expect(one('4300 X 30%'), isNull);
  });

  test('reads past leading prose', () {
    expect(one('買嘢 4300 * 30%'), '1,290');
    expect(one('hello 3+4'), '7');
  });

  test('functions, money and timezone', () {
    expect(one('round 3.14159 2'), '3.14');
    expect(one('fact 5'), '120');
    expect(one('sin 30 deg'), '0.5');
    expect(one('days between 2026-01-01 and 2026-10-30'), '302 days');
    expect(one('3pm HKT in New York'), endsWith('3:00 AM'));
    expect(
      one('compound interest 5000 at 7.5% for 3 years'),
      startsWith('6,211.48'),
    );
    expect(one('30 celsius in fahrenheit'), '86 °F');
  });

  test('step breakdown', () {
    final steps = engine.explain('(2.5+7.5)*1.11/10-15^2');
    expect(steps.first, '2.5 + 7.5 = 10');
    expect(steps.last, '1.11 - 225 = -223.89');
    expect(steps.length, 5);
    expect(engine.explain('2 apples'), isEmpty);
    expect(engine.explain('hello world'), isEmpty);
    // one operation is not "complex" — no + button
    expect(engine.explain('120 + 80'), isEmpty);
    // prose prefix and tag are stripped, same read-past rule as answers
    expect(engine.explain('午餐 120 + 80 * 2 #food').first, '80 * 2 = 160');
  });

  test('pasted P&L note: labels, unicode minus, cents, cross-check', () {
    final r = engine.evaluate([
      r'Take Profit Trader: +$9,623.00',
      r'Topstep: −$10,408.52',
      r'Tradeify: −$5,038.50',
      r'Vest: −$3,383.80',
      r'My Funded Futures: −$1,054.02',
      r'Lucid: −$935.90',
      r'Sim2Funded: −$232.00',
      r'Apex: −$214.40',
      r'TradeSyncer software: −$590.96',
      r'Total expenses: $65,397.03',
      r'Total payouts and credited profits: $53,161.93',
      r'Overall net: −$12,235.10',
      '(Live trading excluded)',
      '合共',
    ]);
    expect(r[0].display, r'$9,623.00');
    expect(r[1].display, r'-$10,408.52'); // unicode minus kept its sign
    expect(r[6].display, r'-$232.00'); // label with a digit still parses
    expect(r[12].display, isNull); // prose in brackets stays quiet
    // the grand total reproduces the note's own net: -12,235.10
    expect(r[13].display, r'-$12,235.10');
  });

  test('strict mode refuses to guess', () {
    final strict = SheetEngine(now: DateTime(2026, 10, 30), strict: true);
    expect(strict.evaluate(['(1+']).first.error, isNotNull);
    expect(strict.evaluate(['午餐 120']).first.display, isNull);
    // the forgiving default still answers prose with its number
    expect(engine.evaluate(['午餐 120']).first.display, '120');
  });

  test('simplified, japanese, and korean formula aliases', () {
    expect(one('7余2'), '1');
    expect(one('7 余 2'), '1');
    expect(one('10余3'), '1');
    expect(one('7餘2'), '1');
    expect(one('100余'), '100');
    expect(one('余额 500'), '500');

    const head = ['2000 + 3000', '100/2', '4300*2', '6+3x30+30'];
    final traditional = engine.evaluate([...head, '合共']).last.display;
    expect(traditional, '13,776');
    for (final word in ['合计', '总共', '总计', '总和', '總共', '總計', '總和']) {
      expect(
        engine.evaluate([...head, word]).last.display,
        traditional,
        reason: word,
      );
    }
    // A line that already states the total must not be added again.
    final stated = engine.evaluate(['10', '20', '合计: 30', '总和']);
    expect(stated[2].display, '30');
    expect(stated.last.display, '30');

    const share = '126.666666667';
    for (final line in [
      '分帳 3 人 380',
      '分账 3 人 380',
      '分账3人380',
      '380 分账 3 人',
      '380 分 3 人',
      '380 分 3 份',
      '夾錢 3 人 380',
      '攤分 3 人 380',
      'split 3 人 380',
      '割り勘 3人 380',
      '割り勘 3人で 380',
      '380 割り勘 3人',
      '3人で割り勘 380',
      '380を3人で割り勘',
      '더치페이 3명 380',
      '엔빵 3명 380',
      '380 엔빵 3명',
      '3명 엔빵 380',
      '3명으로 엔빵 380',
      '380을 3명 엔빵',
    ]) {
      expect(one(line), share, reason: line);
    }
    expect(one(r'$300 더치페이 2명'), r'$150.00');
    expect(one(r'$300 分 2 人'), r'$150.00');

    expect(one('200の10%'), '20');
    expect(one('200 の 10%'), '20');
    expect(one('15%の300'), '45');
    expect(one('15% の 300'), '45');
    expect(one(r'HK$200の10%'), r'HK$20.00');
    expect(one('10%の50%'), '5%');
    expect(one('200의10%'), '20');
    expect(one('200의 10%'), '20');
    expect(one('15%의 300'), '45');
    expect(one(r'HK$200의 10%'), r'HK$20.00');
    expect(one('10%의50%'), '5%');

    // Traditional percent wording is unchanged.
    expect(one('200的5%'), '10');
    expect(one('5%的200'), '10');
    expect(one('20是80的百分之幾'), '25%');
    expect(one('20係80嘅百分之几'), '25%');
    expect(one('打八折 100'), '80');
    expect(one('100 打八折'), '80');
    expect(one('八五折 200'), '170');
  });

  test('text lines stay quiet', () {
    expect(one('hello world'), isNull);
  });

  test('unit object counting', () {
    expect(one('2 apples + 3 apples'), '5 apples');
  });

  test('explain handles unresolved words and references without throwing', () {
    expect(engine.explain('rent * 2'), isEmpty);
    expect(engine.explain('prev + 1'), isEmpty);
    expect(engine.explain('(2.5+7.5)*1.11'), hasLength(2));
    expect(engine.evaluate(['rent = 100', 'rent * 2']).last.display, '200');
  });

  test('line and prev references preserve EU decimals, negatives, and errors', () {
    final eu = SheetEngine(
      now: DateTime(2026, 10, 30, 9),
      format: NumberFormat.eu,
    );
    final euDec = eu.evaluate(['1,234', 'prev + 0']);
    expect((euDec[1].value as NumValue).value, closeTo(1.234, 1e-9));
    expect(euDec[1].display, '1,234');

    final euThousand = eu.evaluate(['1000', 'prev + 1']);
    expect((euThousand[1].value as NumValue).value, 1001);
    expect(euThousand[1].display, '1.001');

    final euNegPow = eu.evaluate(['-5', 'prev ^ 2']);
    expect((euNegPow[1].value as NumValue).value, 25);

    final usNegPow = engine.evaluate(['-5', 'prev ^ 2']);
    expect(usNegPow[1].display, '25');

    final errRef = engine.evaluate(['1/0', 'line 1 + 5']);
    expect(errRef[1].display, isNull);
    expect(errRef[1].value, isNull);

    final usMul = engine.evaluate(['1.25', 'prev * 2']);
    expect(usMul[1].display, '2.5');
  });

  test('EU function calls disambiguate decimal commas vs argument separators', () {
    final eu = SheetEngine(
      now: DateTime(2026, 10, 30, 9),
      format: NumberFormat.eu,
    );
    double numAt(String line) => (eu.evaluate([line]).first.value as NumValue).value;

    expect(numAt('min(1,5; 2,5)'), closeTo(1.5, 1e-9));
    expect(numAt('sqrt(2,25)'), closeTo(1.5, 1e-9));
    expect(numAt('pow(2,8)'), 256);
    expect(numAt('min(1,2)'), 1);
    expect(numAt('round(3,6)'), 3);
    expect(numAt('(1,5)+2'), closeTo(3.5, 1e-9));
  });

  test('references retain dates, durations, percentages and decimal arguments', () {
    final rows = engine.evaluate([
      '2026-04-05',
      'line 1',
      'prev + 1 day',
      '2h 30m',
      'line 4 + 15 min',
    ]);
    expect(rows[1].display, '5 April 2026');
    expect(rows[2].display, '6 April 2026');
    expect(rows[4].display, '2 h 45 min');
    final eu = SheetEngine(format: NumberFormat.eu);
    expect(eu.evaluate(['12,5%', '200 * prev']).last.display, '25');
    expect(eu.evaluate(['1,25', 'min(line 1,2)']).last.display, '1,25');
    expect(eu.evaluate(['1,25', 'min(prev,2)']).last.display, '1,25');
    expect(engine.evaluate(['25', 'prev% of 200']).last.display, '50');
    expect(engine.evaluate(['25', 'prev/prev']).last.display, '1');
    expect(one('line 999 + 4'), isNull);
    expect(one('ln(1)'), '0');
    expect(one('ln1'), '0');
    expect(engine.evaluate(['8', 'ln 1']).last.display, '8');
  });

  test('plain number references still accept units, currency and scale words', () {
    final rows = engine.evaluate([
      '2',
      'prev kg',
      'line 1 USD',
      'line 1 million',
      'line 1 apples',
      'line 1 mod 2',
      'line 2 in g',
    ]);
    expect(rows[1].display, '2 kg');
    expect(rows[2].display, r'$2.00');
    expect(rows[3].display, '2,000,000');
    expect(rows[4].display, '2 apples');
    expect(rows[5].display, '0');
    expect(rows[6].display, '2,000 g');
  });

  test('numeric grammar accepts every spelling of a line reference', () {
    for (final ref in ['prev', 'line 1', 'ln 1']) {
      String? result(String input) => engine.evaluate(['3', input]).last.display;

      expect(result('10 % $ref'), '1', reason: ref);
      expect(result('min 10 $ref'), '3', reason: ref);
      expect(result('pow 2 $ref'), '8', reason: ref);
      expect(result('USD $ref'), r'$3.00', reason: ref);
      expect(result(r'HK$' + ref), r'HK$3.00', reason: ref);
      expect(result('百分之 $ref'), '3%', reason: ref);
      expect(result('200的百分之 $ref'), '6', reason: ref);
      expect(result('200 嘅 百分之 $ref%'), '6', reason: ref);
      expect(result('200 の $ref%'), '6', reason: ref);
    }
    expect(engine.evaluate(['3', '200的prev%']).last.display, '6');
    expect(engine.evaluate(['3', '百分之prev的200']).last.display, '6');
    expect(engine.evaluate(['3', '200的百分之ln 1']).last.display, '6');
    expect(one('min 10 prev'), isNull);
    expect(one('10 % line 99'), isNull);
    expect(one(r'$ln 99'), isNull);
    expect(one('百分之 line 99'), isNull);
    expect(one('10% tax'), '10%');
  });

  test('currency references convert money and reject incompatible values', () {
    final fx = SheetEngine(rates: {'USD': 1, 'HKD': 8});
    for (final ref in ['prev', 'line 1', 'ln 1']) {
      LineResult result(String source, String expression) =>
          fx.evaluate([source, expression]).last;

      expect(result(r'HK$24', 'USD $ref').display, r'$3.00');
      expect(result(r'$3', r'HK$' + ref).display, r'HK$24.00');
      expect(result(r'$3', '$ref HKD').display, r'HK$24.00');
      expect(result('€3', 'EUR $ref').display, '€3.00');
      expect(result('€3', 'USD $ref').error, 'no rate for EUR->USD');
      for (final source in ['5 kg', '25%', '2026-04-05', '2h 30m']) {
        for (final expression in ['USD $ref', r'$' + ref, '$ref USD']) {
          final row = result(source, expression);
          expect(row.engineError, isTrue, reason: '$source → $expression');
          expect(row.display, isNull);
        }
      }
    }
  });

  test('percentage phrases resolve amounts without reformatting references', () {
    final eu = SheetEngine(format: NumberFormat.eu);
    String? result(String input) => eu.evaluate(['2,5', input]).last.display;

    expect(result('prev% off 100'), '97,5');
    expect(result('line 1% of what is 5'), '200');
    expect(result('百分之ln 1的幾是5'), '200');
    expect(result('compound interest 100 at line 1% for 1 year'), '102,5');
    expect(result('compound interest prev at 100% for 1 year'), '5');
    expect(result('line 99% off 100'), isNull);
  });

  test('a non-finite assignment cannot feed later calculations', () {
    final rows = engine.evaluate([
      'price = 1e999',
      '1 / price',
      'if price > 100 then 42 else 1',
      'max(price, 5)',
      'sin(price)',
      'price = 2',
      'price * 3',
    ]);
    expect(rows[0].engineError, isTrue);
    expect(rows[1].display, isNull);
    expect(rows[2].display, isNull);
    expect(rows[3].error, 'non-finite result');
    expect(rows[4].error, 'non-finite result');
    expect(rows.last.display, '6');
  });

  test('financial phrases parse the configured decimal and group marks', () {
    final eu = SheetEngine(format: NumberFormat.eu);
    const phrase = 'compound interest 1.000,50 at 10% for 1 year';
    expect(eu.evaluate([phrase]).single.display, '1.100,55');
    const rate = 'compound interest 100 at 2,5% for 2 years';
    expect(eu.evaluate([rate]).single.display, '105,0625');
    const period = 'compound interest 100 at 21% for 0,5 years';
    expect(eu.evaluate([period]).single.display, '110');
    expect(eu.evaluate(['12,5% off 100']).single.display, '87,5');
    expect(eu.explain('12,5% off 100').last, '= 87,5');
    expect(eu.evaluate(['2,5% of what is 5']).single.display, '200');
    expect(eu.evaluate(['百分之2,5的幾是5']).single.display, '200');
    expect(one('compound interest 1,000.50 at 10% for 1 year'), '1,100.55');
    expect(one('compound interest 1,23 at 10% for 1 year'), isNull);
  });

  test('money aggregates handle average, min, max, and reject mixed units', () {
    final avg = engine.evaluate([r'$10', r'$30', 'average']);
    expect(avg[2].display, r'$20.00');
    expect((avg[2].value as MoneyValue).value, 20);
    expect((avg[2].value as MoneyValue).currency, 'USD');

    final minRes = engine.evaluate([r'$10', r'$30', 'min']);
    expect(minRes[2].display, r'$10.00');

    final maxRes = engine.evaluate([r'$10', r'$30', 'max']);
    expect(maxRes[2].display, r'$30.00');

    final mixed = engine.evaluate([r'$10', '5', 'sum']);
    expect(mixed[2].engineError, isTrue);
    expect(mixed[2].display, isNull);
  });

  test('parseDuration treats m as minutes and date math applies minutes', () {
    final dp = DateParser(now: DateTime(2026, 10, 30, 9));
    expect(dp.parseDuration('5m'), const Duration(minutes: 5));
    expect(dp.parseDuration('5min'), const Duration(minutes: 5));
    expect(dp.parseDuration('5s'), const Duration(seconds: 5));
    expect(dp.parseDuration('2h'), const Duration(hours: 2));

    final nowPlus = engine.evaluate(['now + 5m']).first.value as DateValue;
    expect(nowPlus.date, DateTime(2026, 10, 30, 9, 5));

    final todayPlus = engine.evaluate(['today + 5m']).first.value as DateValue;
    expect(todayPlus.date, DateTime(2026, 10, 30, 0, 5));
  });

  test('evaluator guards log, fact, round, duration addition, percent*money, and currency prefixes', () {
    expect(one('log(8, 2)'), '3');
    expect(one('log(100)'), '2');
    expect(engine.evaluate([r'log(10, $2)']).first.engineError, isTrue);
    expect(engine.evaluate(['log(-1)']).first.engineError, isTrue);
    expect(engine.evaluate(['log(10, 1)']).first.engineError, isTrue);

    expect(engine.evaluate(['fact(10^400)']).first.engineError, isTrue);
    expect(engine.evaluate([r'fact($5)']).first.engineError, isTrue);

    expect(engine.evaluate(['round(10^400)']).first.engineError, isTrue);
    expect(engine.evaluate(['round(3.14, 10^400)']).first.engineError, isTrue);

    final units = UnitRegistry();
    final ctx = EvalContext(
      units: units,
      now: DateTime(2026, 10, 30, 9),
      vars: {'d': const DurationValue(3600)},
    );
    final ev = Evaluator(ctx);
    final dPlusHours = ev.eval(Parser.parseExpression('d + 2 hours', units));
    expect((dPlusHours as DurationValue).seconds, 10800);
    final dPlusSec = ev.eval(Parser.parseExpression('d + 30', units));
    expect((dPlusSec as DurationValue).seconds, 3630);
    final dPlusKg = ev.eval(Parser.parseExpression('d + 5 kg', units));
    expect(dPlusKg, isA<ErrorValue>());

    expect(one(r'10% * $200'), r'$20.00');
    expect(one(r'$200 * 10%'), r'$20.00');

    expect((engine.evaluate([r'NZ$100']).first.value as MoneyValue).currency, 'NZD');
    expect((engine.evaluate([r'AU$100']).first.value as MoneyValue).currency, 'AUD');
    expect((engine.evaluate([r'CA$100']).first.value as MoneyValue).currency, 'CAD');
    expect((engine.evaluate([r'MX$100']).first.value as MoneyValue).currency, 'MXN');
    expect(
      () => Parser.parseExpression(r'ZZ$100', units),
      throwsA(isA<ParseError>()),
    );
  });

  test('conditional comparisons support line refs, money, and units, and reject mismatches', () {
    expect(engine.evaluate(['100', 'if line 1 > 50 then 1 else 0'])[1].display, '1');
    expect(engine.evaluate(['100', 'if prev < 50 then 1 else 0'])[1].display, '0');
    expect(one(r'if $20 > $10 then 1 else 0'), '1');

    final fx = SheetEngine(
      now: DateTime(2026, 10, 30, 9),
      rates: const {'USD': 1, 'HKD': 7.8},
    );
    expect(fx.evaluate([r'if $10 > HK$50 then 1 else 0']).first.display, '1');
    expect(fx.evaluate([r'if $10 > EUR 5 then 1 else 0']).first.display, isNull);

    expect(one('if 2 km > 500 m then 1 else 0'), '1');
    expect(one('if 1 kg < 500 g then 1 else 0'), '0');
    expect(one('if 2 km > 5 kg then 1 else 0'), isNull);
    expect(one('if 5 kg > 3 then 1 else 0'), isNull);
    expect(one(r'if $10 > 5 then 1 else 0'), isNull);
  });
}
