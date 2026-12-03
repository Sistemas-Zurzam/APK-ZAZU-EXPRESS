import 'package:dio/dio.dart';
import '../core/app_config.dart';
import '../models/app_user.dart';
import '../models/ligo_qr.dart';
import '../models/order.dart';
import '../models/payment_method.dart';
import '../models/route_geometry.dart';
import 'token_storage.dart';

class LoginResult {
  const LoginResult({required this.token, required this.user});
  final String token;
  final AppUser user;
}

class ApiService {
  ApiService(this._storage, {Future<void> Function()? onUnauthorized})
    : _dio = Dio(
        BaseOptions(
          baseUrl: AppConfig.baseUrl,
          // El servidor a veces tarda más de 15 s solo en la conexión HTTPS
          // (TLS); con límites más cortos el login y la recepción fallaban
          // aunque el servidor sí terminara respondiendo.
          connectTimeout: const Duration(seconds: 40),
          receiveTimeout: const Duration(seconds: 45),
          headers: {'Accept': 'application/json'},
        ),
      ),
      _refreshDio = Dio(
        BaseOptions(
          baseUrl: AppConfig.baseUrl,
          connectTimeout: const Duration(seconds: 40),
          receiveTimeout: const Duration(seconds: 45),
          headers: {'Accept': 'application/json'},
        ),
      ),
      _onUnauthorized = onUnauthorized {
    _dio.interceptors.add(
      InterceptorsWrapper(
        onRequest: (options, handler) async {
          final token = await _storage.readToken();
          if (token != null && token.isNotEmpty) {
            options.headers['Authorization'] = 'Bearer $token';
          }
          handler.next(options);
        },
        onError: (error, handler) async {
          final request = error.requestOptions;
          if (error.response?.statusCode == 401 &&
              request.extra['authRetry'] == true) {
            if (!_unauthorizedNotified) {
              _unauthorizedNotified = true;
              await _onUnauthorized?.call();
            }
            handler.next(error);
            return;
          }
          if (error.response?.statusCode != 401 ||
              request.extra['authRetry'] == true ||
              request.path.endsWith('/login')) {
            handler.next(error);
            return;
          }

          final token = await _refreshAfterUnauthorized();
          if (token == null) {
            if (!_unauthorizedNotified) {
              _unauthorizedNotified = true;
              await _onUnauthorized?.call();
            }
            handler.next(error);
            return;
          }

          request
            ..headers['Authorization'] = 'Bearer $token'
            ..extra['authRetry'] = true;
          try {
            handler.resolve(await _dio.fetch<dynamic>(request));
          } on DioException catch (retryError) {
            handler.next(retryError);
          }
        },
      ),
    );
  }

  final Dio _dio;
  final Dio _refreshDio;
  final TokenStorage _storage;
  final Future<void> Function()? _onUnauthorized;
  Future<String?>? _refreshingToken;
  bool _unauthorizedNotified = false;

  Future<String?> _refreshAfterUnauthorized() {
    return _refreshingToken ??= _refreshToken().whenComplete(() {
      _refreshingToken = null;
    });
  }

  Future<String?> _refreshToken() async {
    final currentToken = await _storage.readToken();
    if (currentToken == null || currentToken.isEmpty) return null;

    try {
      final response = await _refreshDio.post(
        '/refresh',
        options: Options(headers: {'Authorization': 'Bearer $currentToken'}),
      );
      final root = _asMap(response.data);
      final token =
          _findString(root, ['token', 'access_token']) ??
          _findString(_asMap(root['data']), ['token', 'access_token']);
      if (token == null || token.isEmpty) return null;

      await _storage.replaceToken(token);
      _unauthorizedNotified = false;
      return token;
    } on DioException {
      return null;
    }
  }

  Future<LoginResult> login(String username, String password) async {
    final response = await _dio.post(
      '/login',
      data: {
        'login': username.trim(),
        'username': username.trim(),
        'dni': username.trim(),
        'password': password,
      },
    );
    final root = _asMap(response.data);
    final data = _asMap(root['data']);
    final token =
        _findString(root, ['token', 'access_token']) ??
        _findString(data, ['token', 'access_token']);
    final userJson =
        _asMap(root['user']).isNotEmpty
            ? _asMap(root['user'])
            : (_asMap(data['user']).isNotEmpty ? _asMap(data['user']) : data);
    if (token == null || token.isEmpty || userJson.isEmpty) {
      throw StateError('El login no devolvió token o usuario.');
    }
    _unauthorizedNotified = false;
    final user = AppUser.fromJson(userJson);
    if (_isExplicitNonDriver(userJson, user)) {
      throw StateError('Este usuario no es motorizado.');
    }
    return LoginResult(token: token, user: user);
  }

  Future<List<DeliveryOrder>> getMyOrders() async {
    final response = await _dio.get('/motorizado/mis-pedidos');
    final list = _extractList(response.data, ['pedidos', 'data', 'orders']);
    return list.map((e) => DeliveryOrder.fromJson(_asMap(e))).toList();
  }

  Future<RouteGeometry> getMyRoute(double lat, double lng) async {
    final response = await _dio.get(
      '/motorizado/mi-ruta',
      queryParameters: {'lat': lat, 'lng': lng},
    );
    return RouteGeometry.fromJson(_asMap(response.data));
  }

  Future<void> updateLocation(double lat, double lng) async {
    await _dio.post('/motorizado/ubicacion', data: {'lat': lat, 'lng': lng});
  }

  Future<void> confirmReception(
    String codigo, {
    int? orderId,
    int? operationId,
  }) async {
    await _dio.post(
      '/motorizado/recepcionar',
      data: {
        'codigo': codigo,
        if (orderId != null) 'pedido_id': orderId,
        if (operationId != null) 'operacion_id': operationId,
      },
    );
  }

  /// El backend rechaza la recepción de un pedido que ya fue recepcionado
  /// (p. ej. si la lista local aún no se había actualizado).
  static bool isAlreadyReceivedError(Object error) {
    if (error is! DioException) return false;
    final data = error.response?.data;
    final message =
        (data is Map ? data['message'] ?? data['error'] : data)
            ?.toString()
            .toLowerCase() ??
        '';
    // "Ya fue recepcionado" o, como responde /motorizado/recepcionar, "El
    // pedido debe estar en estado Asignado (estado actual: Recepcionado)".
    final actual = message.split('estado actual').last;
    return (message.contains('ya') &&
            (message.contains('recepcion') || message.contains('recibid'))) ||
        (message.contains('estado actual') &&
            (actual.contains('recepcion') ||
                actual.contains('ruta') ||
                actual.contains('entreg')));
  }

  Future<void> startRoute(int orderId, {int? operationId}) async {
    // Directo al endpoint real: probar antes una ruta inexistente costaba
    // una petición extra (y el servidor es lento en cada una).
    await _dio.post(
      '/motorizado/iniciar-ruta',
      data: {
        'pedido_id': orderId,
        if (operationId != null) 'operacion_id': operationId,
      },
    );
  }

  Future<List<PaymentMethod>> getPaymentMethods(int orderId) async {
    final response = await _dio.get('/motorizado/pedidos/$orderId/medios-pago');
    final list = _extractList(response.data, [
      'medios_pago',
      'metodos_pago',
      'payment_methods',
    ]);
    final methods = list.map((e) => PaymentMethod.fromJson(_asMap(e))).toList();

    // Todos los QR activos de la vista Courier (cualquier empresa). El rol
    // motorizado no tiene acceso a /qrs, por eso vienen en esta respuesta.
    // Si el backend aún no envía `qrs`, se usan las cuentas de cada medio.
    final data = response.data;
    final rawQrs = data is Map ? data['qrs'] : null;
    final qrs =
        rawQrs is List
            ? rawQrs.map((e) => PaymentAccount.fromJson(_asMap(e))).toList()
            : [for (final m in methods) ...m.cuentas];
    // Ligo Pay no está en el catálogo: el backend avisa si se puede ofrecer
    // (configurado y con saldo cobrable para este pedido).
    final rawLigo = data is Map ? data['ligo'] : null;
    final ligo = rawLigo is Map && rawLigo['disponible'] == true;
    return buildPaymentOptions(methods, qrs, ligo: ligo);
  }

  /// Genera el QR de Ligo Pay por el saldo del pedido, o devuelve el que ya
  /// existe (también el que el cliente generó desde el tracking).
  Future<LigoQr> createLigoQr(int orderId) async {
    try {
      final response = await _dio.post('/motorizado/pedidos/$orderId/ligo-qr');
      return LigoQr.fromJson(_asMap(response.data));
    } on DioException catch (error) {
      // Sin saldo o por debajo del mínimo de Ligo: es un estado que se
      // muestra, no un fallo.
      final data = _asMap(error.response?.data);
      if (error.response?.statusCode == 422 && data['status'] != null) {
        return LigoQr.fromJson(data);
      }
      rethrow;
    }
  }

  /// Estado del cobro. No llama a Ligo, solo lee lo que dejó su webhook.
  Future<LigoQr> getLigoQr(int orderId) async {
    final response = await _dio.get('/motorizado/pedidos/$orderId/ligo-qr');
    return LigoQr.fromJson(_asMap(response.data));
  }

  /// Los medios activos del catalogo definen lo que puede elegir el motorizado.
  /// Las cuentas QR se adjuntan al medio configurado por codigo, nombre o alias.
  /// Ligo Pay se agrega solo cuando el backend lo habilita.
  static List<PaymentMethod> buildPaymentOptions(
    List<PaymentMethod> methods,
    List<PaymentAccount> qrs, {
    bool ligo = false,
  }) {
    final activeQrs =
        <int, PaymentAccount>{
          for (final qr in qrs)
            if (qr.activo) qr.id: qr,
        }.values.toList();
    final bankAccounts = activeQrs.where(
      (qr) => qr.paymentCode == 'TRANSFERENCIA',
    );

    final options = <PaymentMethod>[
      if (ligo)
        const PaymentMethod(
          id: ligoMethodId,
          codigo: ligoPayCode,
          nombre: 'Ligo Pay',
          requiereReferencia: false,
          cuentas: [],
          // Lo confirma el webhook de Ligo: no hay captura que pedir.
          requiereComprobante: false,
        ),
    ];
    for (final method in methods) {
      final methodKey = _normalizePaymentLabel(method.codigo);
      final methodNameKey = _normalizePaymentLabel(method.nombre);
      final accounts = <int, PaymentAccount>{
        for (final a in method.cuentas)
          if (a.activo) a.id: a,
        for (final a in activeQrs)
          if (_matchesMethod(a, methodKey, methodNameKey)) a.id: a,
        if (method.codigo.toUpperCase() == 'TRANSFERENCIA')
          for (final a in bankAccounts) a.id: a,
      };
      options.add(method.copyWith(cuentas: accounts.values.toList()));
    }
    return options;
  }

  static String _normalizePaymentLabel(String value) =>
      value.toLowerCase().replaceAll(RegExp(r'[\s_-]+'), '');

  static bool _matchesMethod(
    PaymentAccount account,
    String methodKey,
    String methodNameKey,
  ) {
    final linked = _normalizePaymentLabel(account.medioPagoCodigo ?? '');
    if (linked.isNotEmpty && linked == methodKey) return true;
    final name = _normalizePaymentLabel(account.nombre ?? '');
    final alias = _normalizePaymentLabel(account.alias ?? '');
    return (name.isNotEmpty &&
            (name == methodKey || name == methodNameKey)) ||
        (alias.isNotEmpty &&
            (alias == methodKey || alias == methodNameKey));
  }

  /// Id local de la opción "Ligo Pay" (tampoco existe en el catálogo).
  static const ligoMethodId = -2;

  /// Medio con el que se registra la entrega cobrada con Ligo Pay. El backend
  /// solo la acepta si el webhook de Ligo ya confirmó el pago.
  static const ligoPayCode = 'LIGO PAY';
  static const mixedPaymentCode = 'PAGO MIXTO';

  Future<void> confirmDelivery(
    int orderId, {
    int? operationId,
    required List<String> evidencePaths,
    String? medioPago,
    String? medioPagoDigital,
    String? yapeAlias,
    double? montoEfectivo,
    String? nroOperacion,
    String? paymentProofPath,
    String proveedor = 'Agencia',
  }) async {
    if (evidencePaths.length != 2) {
      throw ArgumentError.value(
        evidencePaths.length,
        'evidencePaths',
        'La entrega requiere exactamente dos fotos de evidencia.',
      );
    }

    final firstPath = evidencePaths[0];
    final secondPath = evidencePaths[1];
    final firstName = firstPath.split(RegExp(r'[\\/]')).last;
    final secondName = secondPath.split(RegExp(r'[\\/]')).last;
    final paymentProofName = paymentProofPath?.split(RegExp(r'[\\/]')).last;
    await _postFirstAvailable(
      ['/motorizado/entregar', '/apk/confirmar-entrega'],
      // Subir 3 fotos por datos móviles, con un servidor lento, supera con
      // facilidad los 45 s generales: la entrega fallaba a medio envío.
      options: Options(
        sendTimeout: const Duration(seconds: 120),
        receiveTimeout: const Duration(seconds: 120),
      ),
      dataBuilder:
          () => FormData.fromMap({
            'pedido_id': orderId,
            if (operationId != null) 'operacion_id': operationId,
            // Se conserva `foto` para mantener compatibilidad con el
            // contrato existente y se agrega la segunda evidencia.
            'foto': MultipartFile.fromFileSync(firstPath, filename: firstName),
            'foto_2': MultipartFile.fromFileSync(
              secondPath,
              filename: secondName,
            ),
            if (medioPago != null && medioPago.isNotEmpty)
              'medio_pago': medioPago,
            'proveedor': proveedor,
            if (medioPagoDigital != null && medioPagoDigital.isNotEmpty)
              'medio_pago_digital': medioPagoDigital,
            if (yapeAlias != null && yapeAlias.isNotEmpty)
              'yape_alias': yapeAlias,
            if (montoEfectivo != null) 'monto_efectivo': montoEfectivo,
            if (nroOperacion != null && nroOperacion.isNotEmpty)
              'nro_operacion': nroOperacion,
            // El comprobante del pago digital es la tercera evidencia: el
            // backend solo guarda foto, foto_2 y foto_3.
            if (paymentProofPath != null && paymentProofPath.isNotEmpty)
              'foto_3': MultipartFile.fromFileSync(
                paymentProofPath,
                filename: paymentProofName,
              ),
          }),
    );
  }

  Future<void> rescheduleOrder(
    int orderId,
    String reason,
    String newDate, {
    int? operationId,
  }) async {
    await _dio.post(
      '/motorizado/reprogramar',
      data: {
        'pedido_id': orderId,
        if (operationId != null) 'operacion_id': operationId,
        'motivo': reason,
        'nueva_fecha': newDate,
      },
    );
  }

  Future<void> markNotDelivered(
    int orderId, {
    required String reason,
    required String evidencePath,
  }) async {
    final evidenceName = evidencePath.split(RegExp(r'[\\/]')).last;
    await _dio.post(
      '/motorizado/no-entregado',
      options: Options(
        sendTimeout: const Duration(seconds: 120),
        receiveTimeout: const Duration(seconds: 120),
      ),
      data: FormData.fromMap({
        'pedido_id': orderId,
        'motivo': reason.trim(),
        'foto': MultipartFile.fromFileSync(
          evidencePath,
          filename: evidenceName,
        ),
      }),
    );
  }

  Future<void> registerDriver(Map<String, dynamic> data) async {
    try {
      await _dio.post('/apk/register', data: data);
    } on DioException catch (e) {
      if (e.response?.statusCode == 404 || e.response?.statusCode == 405) {
        await _dio.post('/registro-motorizado', data: data);
        return;
      }
      rethrow;
    }
  }

  static Map<String, dynamic> _asMap(dynamic value) {
    if (value is Map<String, dynamic>) return value;
    if (value is Map) return value.map((k, v) => MapEntry(k.toString(), v));
    return <String, dynamic>{};
  }

  static String? _findString(Map<String, dynamic> map, List<String> keys) {
    for (final key in keys) {
      final value = map[key];
      if (value != null && value.toString().isNotEmpty) return value.toString();
    }
    return null;
  }

  static List<dynamic> _extractList(dynamic raw, List<String> keys) {
    if (raw is List) return raw;
    final map = _asMap(raw);
    for (final key in keys) {
      final value = map[key];
      if (value is List) return value;
      if (value is Map) {
        final nested = _extractList(value, keys);
        if (nested.isNotEmpty) return nested;
      }
    }
    return const [];
  }

  Future<Response<dynamic>> _postFirstAvailable(
    List<String> paths, {
    dynamic data,
    dynamic Function()? dataBuilder,
    Options? options,
  }) async {
    DioException? lastNotFound;
    for (final path in paths) {
      try {
        return await _dio.post(
          path,
          data: dataBuilder?.call() ?? data,
          options: options,
        );
      } on DioException catch (error) {
        if (error.response?.statusCode == 404 && path != paths.last) {
          lastNotFound = error;
          continue;
        }
        rethrow;
      }
    }
    throw lastNotFound ?? StateError('No se encontró un endpoint disponible.');
  }

  static bool _isExplicitNonDriver(Map<String, dynamic> json, AppUser user) {
    final rawRole =
        '${json['role'] ?? json['rol'] ?? json['role_name'] ?? ''}'
            .toLowerCase();
    if (rawRole.contains('motorizado') || rawRole.contains('driver')) {
      return false;
    }
    if (rawRole.isNotEmpty) return true;

    final hasRoleId = json.containsKey('role_id') || json.containsKey('rol_id');
    return hasRoleId && user.roleId != 6;
  }
}
