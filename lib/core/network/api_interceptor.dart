import 'package:dio/dio.dart';
import '../storage/secure_storage_service.dart';
import '../constants/api_endpoints.dart';

class AuthInterceptor extends QueuedInterceptor {
  final SecureStorageService _secureStorage;
  final Dio _dio;

  AuthInterceptor({
    required SecureStorageService secureStorage,
    required Dio dio,
  })  : _secureStorage = secureStorage,
        _dio = dio;

  @override
  Future<void> onRequest(
    RequestOptions options,
    RequestInterceptorHandler handler,
  ) async {
    // Add auth token if not an unauthenticated endpoint
    final isAuthEndpoint = options.path.contains('/auth/login') ||
        options.path.contains('/auth/register') ||
        options.path.contains('/auth/refresh');

    if (!isAuthEndpoint) {
      final token = await _secureStorage.getAccessToken();
      if (token != null && token.isNotEmpty) {
        options.headers['Authorization'] = 'Bearer $token';
      }
    }

    if (options.data is FormData) {
      // Let Dio generate the proper multipart/form-data; boundary=... header
      options.headers.remove('Content-Type');
    } else {
      options.headers['Content-Type'] ??= 'application/json';
    }
    options.headers['Accept'] = 'application/json';

    return handler.next(options);
  }

  @override
  Future<void> onError(
    DioException err,
    ErrorInterceptorHandler handler,
  ) async {
    final requestOptions = err.requestOptions;
    final isAuthEndpoint = requestOptions.path.contains('/auth/login') ||
        requestOptions.path.contains('/auth/register') ||
        requestOptions.path.contains('/auth/refresh');
    final alreadyRetried = requestOptions.extra['_authRetried'] == true;

    // Handle 401 Unauthorized for token refresh without deadlocking QueuedInterceptor
    if (err.response?.statusCode == 401 && !isAuthEndpoint && !alreadyRetried) {
      final refreshToken = await _secureStorage.getRefreshToken();
      if (refreshToken != null && refreshToken.isNotEmpty) {
        // Use a dedicated Dio instance without AuthInterceptor to avoid deadlocking QueuedInterceptor
        final refreshDio = Dio(
          BaseOptions(
            baseUrl: _dio.options.baseUrl,
            connectTimeout: _dio.options.connectTimeout,
            receiveTimeout: _dio.options.receiveTimeout,
            responseType: ResponseType.json,
            headers: const {'Accept': 'application/json'},
          ),
        );

        try {
          final response = await refreshDio.post(
            ApiEndpoints.refreshToken,
            data: {
              'refreshToken': refreshToken,
              'refresh_token': refreshToken,
            },
          );

          if (response.statusCode == 200 && response.data is Map) {
            final data = Map<String, dynamic>.from(response.data as Map);
            final newAccess =
                (data['accessToken'] ?? data['token'] ?? data['access_token'])
                    ?.toString();
            final newRefresh =
                (data['refreshToken'] ?? data['refresh_token'])?.toString() ??
                    refreshToken;

            if (newAccess != null && newAccess.isNotEmpty) {
              await _secureStorage.saveAuthTokens(
                accessToken: newAccess,
                refreshToken: newRefresh,
              );

              // Retry original request via the clean Dio instance with the refreshed token
              requestOptions.headers['Authorization'] = 'Bearer $newAccess';
              requestOptions.extra['_authRetried'] = true;
              if (requestOptions.data is FormData) {
                requestOptions.headers.remove('Content-Type');
              }

              final retryResponse = await refreshDio.fetch(requestOptions);
              return handler.resolve(retryResponse);
            }
          }

          // Refresh response did not contain a valid token; clear session cleanly
          await _clearSessionSafely();
        } catch (_) {
          // Refresh failed; clear session cleanly and propagate original error
          await _clearSessionSafely();
        } finally {
          refreshDio.close();
        }
      }
    }

    return handler.next(err);
  }

  Future<void> _clearSessionSafely() async {
    try {
      await _secureStorage.clearSession();
    } catch (_) {}
  }
}

