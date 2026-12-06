import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import '../engine/values.dart';

/// Daily ECB rates via frankfurter.app (no key, CORS-friendly).
/// Falls back to the last cached copy, then to a small built-in table, so the
/// calculator always works offline.
class Rates {
  static const _key = 'tallynote.rates.v1';
  static const _dateKey = 'tallynote.rates.date.v1';

  static const Map<String, double> fallback = defaultExchangeRates;

  static Map<String, double> merge(Map<String, double> incoming) => {
    ...fallback,
    ...incoming,
  };

  static Map<String, double> current = fallback;
  static String? updatedDate;
  static bool fromNetwork = false;

  static Future<void> load({bool allowNetwork = true}) async {
    final prefs = await SharedPreferences.getInstance();
    final cached = prefs.getString(_key);
    if (cached != null) {
      try {
        current = merge({
          for (final e in (jsonDecode(cached) as Map).entries)
            e.key as String: (e.value as num).toDouble(),
        });
        updatedDate = prefs.getString(_dateKey);
      } on Object {
        // keep fallback if cached rates are unreadable
      }
    }
    if (allowNetwork) await refresh();
  }

  static Future<bool> refresh() async {
    try {
      final res = await http
          .get(Uri.parse('https://api.frankfurter.app/latest?from=USD'))
          .timeout(const Duration(seconds: 8));
      if (res.statusCode != 200) return false;
      final body = jsonDecode(res.body) as Map<String, dynamic>;
      final rates = (body['rates'] as Map).map(
        (k, v) => MapEntry(k as String, (v as num).toDouble()),
      );
      rates['USD'] = 1;
      final merged = merge(rates);
      current = merged;
      updatedDate = body['date'] as String?;
      fromNetwork = true;
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_key, jsonEncode(merged));
      if (updatedDate != null) await prefs.setString(_dateKey, updatedDate!);
      return true;
    } on Object {
      return false;
    }
  }
}
