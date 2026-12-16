/// 書源用的網路請求：用 App 的 dio（有代理設定、cookie），自己處理轉址，
/// POST 被 301/302/303 轉址時改用 GET（和瀏覽器一樣）。
library;

import 'dart:convert';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:venera/network/app_dio.dart';

import 'analyze_url.dart';

final _dio = AppDio(
  BaseOptions(
    responseType: ResponseType.bytes,
    validateStatus: (_) => true,
    followRedirects: false,
  ),
  const Duration(seconds: 20),
);

Future<FetchResult> appFetch(UrlRequest req) async {
  var url = req.url;
  var method = req.method;
  var body = req.body;
  for (var i = 0; i < 6; i++) {
    final res = await _dio.request<List<int>>(
      url,
      data: body == null ? null : Uint8List.fromList(utf8.encode(body)),
      options: Options(
        method: method,
        headers: req.headers,
        responseType: ResponseType.bytes,
        followRedirects: false,
      ),
    );
    final code = res.statusCode ?? 0;
    final location = res.headers.value('location');
    if (code >= 300 && code < 400 && location != null) {
      url = Uri.parse(res.realUri.toString()).resolve(location).toString();
      if (code != 307 && code != 308) {
        method = 'GET';
        body = null;
      }
      continue;
    }
    final bytes = Uint8List.fromList(res.data ?? const []);
    final charset = req.charset;
    final contentType = res.headers.value('content-type');
    // 大的網頁在背景 isolate 解碼（GBK 解碼很花時間）
    final text = bytes.length < 20000
        ? decodeBody(bytes, charset: charset, contentType: contentType)
        : await Isolate.run(() => decodeBody(bytes, charset: charset, contentType: contentType));
    return FetchResult(
      body: text,
      url: res.realUri.toString(),
      code: code,
      headers: {for (final e in res.headers.map.entries) e.key: e.value.join(',')},
    );
  }
  throw Exception('轉址太多次');
}

/// 下載圖片（封面）。失敗回傳 null。
Future<Uint8List?> fetchBytes(String url, {Map<String, String>? headers}) async {
  try {
    final res = await _dio.get<List<int>>(
      url,
      options: Options(
        responseType: ResponseType.bytes,
        followRedirects: true,
        headers: {'User-Agent': defaultUserAgent, ...?headers},
      ),
    );
    if ((res.statusCode ?? 0) >= 400 || res.data == null || res.data!.isEmpty) return null;
    return Uint8List.fromList(res.data!);
  } catch (_) {
    return null;
  }
}
