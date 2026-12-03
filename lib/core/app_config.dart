class AppConfig {
  // Los builds normales siguen apuntando a producción. El APK de pruebas
  // puede cambiar el servidor mediante --dart-define sin modificar este valor.
  static const baseUrl = String.fromEnvironment(
    'API_BASE_URL',
    defaultValue: 'https://zazu.com.pe/api',
  );
  static const googleMapsKey = String.fromEnvironment(
    'GOOGLE_MAPS_API_KEY',
    defaultValue: 'TU_API_KEY_AQUI',
  );
}
