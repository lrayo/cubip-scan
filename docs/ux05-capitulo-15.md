# UX-05. Textos para la tabla de errores del capítulo 15

Para Guía. La app ya los usa. No cambian los demás conflictos (etiqueta de otra bodega, etiqueta ya activa, clave repetida, falta de stock).

| Caso | Texto |
|---|---|
| 409 `RFID_RECEIPT_OVERLAP` | Este producto ya entró por la web en esta bodega. No se puede ingresar también por RFID. |
| Sin permiso para confirmar | Llama a tu jefe de bodega |
| Botón, solo con permiso | Confirmar que es otra mercancía |
| Cerrar el aviso sin registrar | Volver |
| Motivo fuera de 10 a 500 caracteres, ya recortado | El motivo debe tener entre 10 y 500 caracteres. |
| 400 `RFID_OVERLAP_REASON_REQUIRED` | Escribe un motivo de 10 a 500 caracteres para confirmar que es otra mercancía. |
| 400 `RFID_OVERLAP_REASON_INVALID` | El motivo debe tener entre 10 y 500 caracteres. |
| 400 `RFID_OVERLAP_ACK_INVALID` | La lista de recepciones a confirmar no es válida. |
| 403 `RFID_OVERLAP_ACK_FORBIDDEN` | No puedes confirmar que es otra mercancía. Llama a tu jefe de bodega. |
| Nombre vacío | Sin asignar |
| Más de cinco recepciones | y N más |
| Fecha | día/mes/año y hora local |

Cada fila del aviso muestra número de movimiento, cantidad, fecha y hora, y quién. No se muestra el identificador interno de la persona. Se listan las cinco más recientes.
