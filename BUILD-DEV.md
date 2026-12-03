# APK de pruebas

Desde la raíz del proyecto, genera el APK conectado al servidor de desarrollo:

```powershell
flutter build apk --debug --dart-define=API_BASE_URL=https://api-dev.zazu.com.pe/api
```

El archivo generado es `build/app/outputs/flutter-apk/app-debug.apk`. Tiene el
identificador `com.zazu.driver.dev` y aparece como **ZAZU Driver Pruebas**, así
que se instala junto al APK de producción. Los builds que no definan
`API_BASE_URL` conservan `https://zazu.com.pe/api`.
