# High-level API: execution of the METRIC chain ---------------------------------
#
# Purpose: run the METRIC chain of a preset on prepared inputs (cell values of
#   the working grid, R/api-prepare.R), in the order of dev/specs/presets.md
#   section 2:
#     solar geometry -> pressure -> z_om, wind at the blending height
#     -> anchors (before Rn: incoming longwave from the cold anchor, P0-3,
#        M5-11) -> tau_sw -> Rs_in -> eps_a -> RL_in, RL_out -> Rn -> G
#     -> lambda -> anchor conditions -> H calibration (phases A and B)
#     -> LE -> ET_inst -> ETrF -> ETa_24
#   keeping each intermediate product and the flags of every stage. Only
#   ef_*() functions compute; this file passes their outputs on, applies the
#   minimum z_om of the preset (workflow_zom_floor(), flagged, M5-24), its
#   terrain rule (workflow_terrain_rule(), flagged, M5-25) and its ETrF
#   threshold (workflow_etrf_max(), flagged, M5-30), converts
#   between the terra cell order and the wide matrices of the core, and
#   builds the flag words of the result.
#
# Contents (all internal):
#   workflow_matrix(), workflow_cells()   cell order <-> wide matrices
#   workflow_zom_floor()                  minimum z_om of the preset (M5-24)
#   workflow_terrain_reference()          reference elevations of the rule
#   workflow_terrain_rule()               terrain rule of the preset (M5-25)
#   workflow_anchor_qa()                  strict QA of the anchor candidates
#   workflow_anchor_pixels()              anchors resting on one pixel (M5-29)
#   workflow_etrf_max()                   ETrF above the preset threshold
#   workflow_metric()                     the chain
#   workflow_cell_records()               flag records -> terra cells
#   workflow_flag_word()                  flag records -> flag word
#   ef_flags_workflow()                   registry rows of the workflow

#' Wide matrix of a layer in terra cell order
#'
#' @param v Numeric (or logical) vector in terra cell order.
#' @param nr,nc Rows and columns of the grid.
#' @return A matrix `nr` x `nc` (rows and columns of the grid).
#' @noRd
workflow_matrix <- function(v, nr, nc) {
  matrix(v, nrow = nr, ncol = nc, byrow = TRUE)
}

#' Values of a wide matrix in terra cell order
#'
#' @param m A matrix with the rows and columns of the grid, or a scalar.
#' @param n Number of cells (used for scalars).
#' @return A vector in terra cell order.
#' @noRd
workflow_cells <- function(m, n) {
  if (is.null(dim(m))) {
    return(rep_len(as.vector(m), n))
  }
  as.vector(t(m))
}

#' Terra cell of positions of a wide matrix
#'
#' @param pos Integer positions (column-major) in an `nr` x `nc` matrix.
#' @param nr,nc Rows and columns.
#' @return Integer terra cell numbers (row-major).
#' @noRd
workflow_pos_to_cell <- function(pos, nr, nc) {
  row <- (pos - 1L) %% nr + 1L
  col <- (pos - 1L) %/% nr + 1L
  as.integer((row - 1L) * nc + col)
}

#' Cell-scope flag records of the core expressed on terra cells
#'
#' The dispatchers of the core flag positions of the matrices they received
#' (column-major); the result refers every cell-scope record to terra cells
#' and names the layer in `target` (dev/ARCHITECTURE.md 3.5), as the surface
#' state does.
#'
#' @param records List of `earthflux_flag` records.
#' @param target Name of the layer.
#' @param nr,nc Rows and columns of the grid.
#' @return The records (cell scope only), with `index`, `n_total` and
#'   `target` updated.
#' @noRd
workflow_cell_records <- function(records, target, nr, nc) {
  cell <- Filter(function(f) identical(f$scope, "cell"), records)
  lapply(cell, function(f) {
    if (f$n_total == nr * nc) {
      f$index <- sort(workflow_pos_to_cell(f$index, nr, nc))
    }
    f$n_total <- as.integer(nr * nc)
    f$target <- target
    f
  })
}

#' Merge cell records by code and target, restricted to evaluated cells
#'
#' One record per code and layer (e.g. `EF_INPUT_NA` of the
#' transmissivity and of the shortwave, both on `rs_in`), with the indices
#' restricted to the cells evaluated (inside the AOI); records left without
#' flagged cells are dropped (dev/specs/flags.md 6.7: only codes that hold).
#'
#' @param records Cell-scope records on terra cells.
#' @param evaluated Logical per cell.
#' @return A list of `earthflux_flag` records.
#' @noRd
workflow_merge_records <- function(records, evaluated) {
  if (length(records) == 0L) {
    return(list())
  }
  key <- vapply(records, function(f) paste(f$code, f$target), "")
  out <- lapply(unique(key), function(k) {
    group <- records[key == k]
    f <- group[[1L]]
    idx <- sort(unique(unlist(lapply(group, `[[`, "index"))))
    f$index <- as.integer(idx[evaluated[idx]])
    f$n_flagged <- length(f$index)
    f
  })
  Filter(function(f) f$n_flagged > 0L, out)
}

#' Flag word of a layer from cell-scope records
#'
#' Bits of the registry (read by code, never fixed); `NA` where the cell is
#' not evaluated (outside the AOI), 0 where evaluated and no condition
#' holds (dev/specs/flags.md 6.3).
#'
#' @param records Cell-scope records on terra cells
#'   (`workflow_cell_records()`).
#' @param evaluated Logical per cell.
#' @return Integer vector in terra cell order.
#' @noRd
workflow_flag_word <- function(records, evaluated) {
  reg <- ef_flag_registry()
  word <- ifelse(evaluated, 0L, NA_integer_)
  for (f in records) {
    b <- reg$bit[match(f$code, reg$code)]
    if (is.na(b) || length(f$index) == 0L) next
    i <- f$index[evaluated[f$index]]
    word[i] <- bitwOr(word[i], bitwShiftL(1L, b))
  }
  word
}

#' Registry rows of the workflow
#'
#' `EF_H_ZOM_FLOOR_APPLIED` (decision M5-24, dev/specs/sensible-heat.md
#' SH-02): the presets raise the momentum roughness length of
#' `ef_zom(method = "lai")` to the minimum of the preset (0.005 m,
#' `CANDIDATA`) where 0.018 LAI is below it, and flag the cell. Class I-m
#' (the minimum is part of the roughness rule of the preset), `info`, cell
#' scope, bit 1 of the `H` stage (the bit planned in dev/specs/flags.md
#' 6.4). Registered with a `CANDIDATA` rule by decision of the author, as
#' `EF_G_LOW_LAI_BRANCH` (exception to dev/specs/flags.md 7, point 3).
#' Raised by `workflow_zom_floor()`. It replaces `EF_H_ZOM_UNDEFINED`
#' (M5-13, retired with its bit kept as occupied, `ef_flag_retired()`).
#'
#' `EF_H_TERRAIN_RULE_APPLIED` (decision M5-25, dev/specs/presets.md 4.1):
#' the terrain rule of the preset excluded the cell, because its elevation
#' lies outside the elevation range of the calibration (the anchors of a
#' preliminary selection and, with one station, the station) by more than
#' the limit of the preset (500 m in `idaho2002_elev`, 250 m in
#' `idaho2002_flat`, `CANDIDATA`); the cell holds no anchor and is `NA`
#' in every layer of the result. Class I-m (the
#' limit is part of the rule of the preset), `info` (cause of an `NA`,
#' dev/specs/flags.md 5.3), cell scope, bit 11 of the `H` stage (the next
#' free bit, dev/specs/flags.md 6.4): the rule bounds the domain where one
#' calibration of dT holds. Registered with its `CANDIDATA` limit by
#' decision of the author (exception to dev/specs/flags.md 7, point 3, as
#' `EF_H_ZOM_FLOOR_APPLIED`). Raised by `workflow_terrain_rule()`.
#'
#' `EF_ET_ETRF_IMPLAUSIBLE` (decision M5-30, dev/specs/flags.md 4.2): the
#' ETrF of the cell is above the threshold `et$etrf_max` of the preset
#' (1.1 in both presets: the upper end of the range of ETrF the SEBAL Idaho
#' manual expects, "ETrF > 1, perhaps up to 1.1" for a well established
#' field of alfalfa or corn, Waters et al., 2002, p. 35; an expected range,
#' used as a mark, `CANDIDATA` as a control threshold); the value is
#' reported unchanged. Moved from class II to class I by decision of the
#' author, as `EF_SURF_VIEW_ANGLE_HIGH` (M5-26): the threshold is an
#' explicit option of the preset and the flag means "ETrF above the
#' threshold chosen", not a verified plausible range (ET-D5 stays open).
#' `warning`, cell scope,
#' bit 6 of the `ET` stage (the next free bit, dev/specs/flags.md 6.4).
#' Raised by `workflow_etrf_max()`.
#'
#' @return A data frame built with `ef_flag_rows()`.
#' @noRd
ef_flags_workflow <- function() {
  ef_flag_rows(
    code = c("EF_H_ZOM_FLOOR_APPLIED", "EF_H_TERRAIN_RULE_APPLIED",
             "EF_ET_ETRF_IMPLAUSIBLE"),
    stage = c("H", "H", "ET"),
    severity = c("info", "info", "warning"),
    scope = c("cell", "cell", "cell"),
    bit = c(1L, 11L, 6L),
    error_class = c(NA_character_, NA_character_, NA_character_),
    description = c(
      paste0(
        "The momentum roughness length of the method is below the minimum ",
        "of the preset and was raised to that minimum."
      ),
      paste0(
        "The terrain rule of the preset excluded the cell: its elevation ",
        "lies outside the elevation range of the calibration by more than ",
        "the limit of the preset."
      ),
      paste0(
        "The ETrF of the cell is above the threshold of the preset; ",
        "the value is reported unchanged."
      )
    ),
    spec = c("dev/specs/flags.md 4.2; dev/specs/sensible-heat.md 5.6",
             "dev/specs/flags.md 4.2; dev/specs/presets.md 4.1",
             "dev/specs/flags.md 4.2; dev/specs/presets.md 4.2"),
    since = c("0.1.0.9000", "0.1.0.9000", "0.1.0.9000")
  )
}

#' ETrF above the threshold of a preset
#'
#' Flags with `EF_ET_ETRF_IMPLAUSIBLE` the cells whose ETrF is above
#' `etrf_max` (decision M5-30; dev/specs/presets.md 4.2). In METRIC the
#' cold anchor sets ETrF = 1.05; cells colder than it (datum surface
#' temperature below that of the cold anchor) take dT below its value by
#' extrapolation of the linear dT and an ETrF above 1.05
#' (`EF_H_DT_EXTRAPOLATED_COLD`; dev/verification/etrf-above-cold-anchor.md).
#' The presets use 1.1, the upper end of the expected range of the SEBAL
#' Idaho manual (Waters et al., 2002, p. 35), as a mark (`CANDIDATA` as a
#' control threshold). Values are never modified; missing values are not
#' flagged.
#'
#' @param etrf Numeric (matrix) of ETrF from `ef_etrf()`.
#' @param etrf_max Numeric scalar, `> 0` (1.1 in the presets).
#' @return A list: `above` (logical, same shape) and `flags` (the result of
#'   `ef_flag_set()`, cell scope, positions of `as.vector(etrf)`).
#' @noRd
workflow_etrf_max <- function(etrf, etrf_max) {
  check_scalar(etrf_max, "etrf_max", lower = 0, lower_inclusive = FALSE)
  above <- !is.na(etrf) & etrf > etrf_max
  list(
    above = above,
    flags = ef_flag_set(list(EF_ET_ETRF_IMPLAUSIBLE = as.vector(above)),
                        scope = "cell")
  )
}

#' Anchors resting on a single pixel
#'
#' Decision M5-29. The calibration point of each anchor class aggregates
#' the anchor pixels of that class (`aggregate` of the preset); when a
#' class has one pixel (the object flag `EF_ANCHOR_SINGLE_PIXEL`, `info`),
#' the calibration of dT rests on the temperature of that pixel alone,
#' without the averaging of its noise. In the Cauquenes scene a single
#' cold pixel at a forest edge left 16.5 % of the cells colder than the
#' cold anchor, most with ETrF above 1.05
#' (dev/verification/etrf-above-cold-anchor.md). The flag alone is easy to
#' miss, so a warning of class `earthflux_anchor_single_pixel_warning` is
#' emitted (fields `types`, `n_pixels`, `fraction_beyond`), with the
#' fraction of the cells beyond each such anchor. No threshold: every
#' single-pixel anchor warns. Nothing is changed.
#'
#' @param anchors The `earthflux_anchors` object of the final selection.
#' @param beyond Named numeric (`cold`, `hot`): the fraction of the cells
#'   with a datum surface temperature that are colder than the cold anchor
#'   and hotter than the hot anchor; `NULL` to omit it.
#' @param call The call to report.
#' @return A list (recorded in `provenance$scene$anchor_pixels`):
#'   `n_pixels` (named integer, `cold` and `hot`), `single_pixel`
#'   (character, the classes with one pixel), `fraction_beyond` and
#'   `warned`.
#' @noRd
workflow_anchor_pixels <- function(anchors, beyond = NULL, call = NULL) {
  cp <- anchors$calibration_points
  n <- stats::setNames(as.integer(cp$n_pixels), cp$type)
  n <- n[intersect(c("cold", "hot"), names(n))]
  single <- names(n)[n == 1L]
  out <- list(n_pixels = n, single_pixel = single,
              fraction_beyond = beyond, warned = length(single) > 0L)
  if (out$warned) {
    side <- c(cold = "colder", hot = "hotter")
    detail <- if (is.null(beyond)) "" else {
      parts <- sprintf("%.1f %% of the cells are %s than the %s anchor",
                       100 * beyond[single], side[single], single)
      paste0(" ", paste(parts, collapse = "; "), ".")
    }
    ef_warn(
      sprintf(paste0("The %s anchor of the scene rests on a single pixel ",
                     "(EF_ANCHOR_SINGLE_PIXEL): the calibration of dT ",
                     "depends on the temperature of that pixel alone.%s ",
                     "Check the anchor (`$anchors`) and the cells beyond ",
                     "it (EF_H_DT_EXTRAPOLATED_COLD, ",
                     "EF_H_DT_EXTRAPOLATED_HOT, EF_ET_ETRF_IMPLAUSIBLE; ",
                     "`summary()`)."),
              paste(single, collapse = " and "), detail),
      class = "earthflux_anchor_single_pixel_warning",
      types = single, n_pixels = n, fraction_beyond = beyond, call = call
    )
  }
  out
}

#' Minimum momentum roughness length of a preset
#'
#' Raises the momentum roughness length to `zom_min` where the method gives
#' less (z_om = 0.018 LAI is 0 where LAI = 0, which `ef_ustar()` rejects),
#' and flags those cells with `EF_H_ZOM_FLOOR_APPLIED` (decision M5-24;
#' dev/specs/sensible-heat.md 5.6, SH-02). The minimum is `CANDIDATA`: the
#' SEBAL Idaho manual gives z_om = 0.018 LAI only for agricultural areas
#' (p. 27, Eq. 31a) and land-use values in its appendix 2 (water 0.0005 m,
#' snow 0.005 m, among others) with no value for bare soil. Missing values
#' stay missing.
#'
#' @param zom Numeric (matrix) of z_om from `ef_zom()` \[m\].
#' @param zom_min Numeric scalar \[m\], `> 0`.
#' @return A list: `zom` (same shape), `floored` (logical, same shape) and
#'   `flags` (the result of `ef_flag_set()`, cell scope, positions of
#'   `as.vector(zom)`).
#' @noRd
workflow_zom_floor <- function(zom, zom_min) {
  check_scalar(zom_min, "zom_min", lower = 0, lower_inclusive = FALSE)
  floored <- !is.na(zom) & zom < zom_min
  zom[floored] <- zom_min
  list(
    zom = zom,
    floored = floored,
    flags = ef_flag_set(list(EF_H_ZOM_FLOOR_APPLIED = as.vector(floored)),
                        scope = "cell")
  )
}

#' Terrain rule of a preset
#'
#' Decision M5-25 (dev/specs/presets.md 4.1, `CANDIDATA`; amended on
#' 2026-11-11): METRIC calibrates one linear dT = a + b Ts_datum between two
#' anchors and applies it with one weather forcing (Waters et al., 2002:
#' "one basic assumption in SEBAL is that climate conditions are uniform
#' within the area of interest", p. 70); the datum surface temperature
#' corrects the elevation with one lapse rate, which the manual gives
#' "under neutral stability conditions" (appendix 12, p. 95). The relation
#' is calibrated over the elevations of its references (the two anchors
#' and, with one station, the station: datum of Ts and site of the
#' forcing); the presets exclude only the extrapolation beyond that range
#' by more than `max_difference`: the excluded cells hold no anchor and are
#' `NA` in every layer of the result, flagged with
#' `EF_H_TERRAIN_RULE_APPLIED`. Cells between the references are kept,
#' however far from each of them. Cells without elevation are not flagged
#' (they are `NA` anyway).
#'
#' \deqn{excluded = z < \min(z_{ref}) - \Delta z_{max} \;\lor\;
#'   z > \max(z_{ref}) + \Delta z_{max}}
#'
#' @param elevation Numeric (matrix) \[m\].
#' @param reference Numeric vector \[m\], finite: the reference elevations
#'   of the calibration (`workflow_terrain_reference()`); one value gives
#'   the interval centred on it.
#' @param max_difference Numeric scalar \[m\], `> 0`.
#' @return A list: `excluded` and `below` (logical, the shape of
#'   `elevation`, no `NA`; `below`: excluded below the range), `range`
#'   (named numeric: `lower`, `upper`, the kept elevations \[m\]) and
#'   `flags` (the result of `ef_flag_set()`, cell scope, positions of
#'   `as.vector(elevation)`).
#' @noRd
workflow_terrain_rule <- function(elevation, reference, max_difference) {
  check_scalar(max_difference, "max_difference", lower = 0,
               lower_inclusive = FALSE)
  if (!is.numeric(reference) || length(reference) == 0L ||
      !all(is.finite(reference)) || !is.finite(max_difference)) {
    ef_abort(paste0("`reference` must be finite elevations and ",
                    "`max_difference` a finite limit."),
             class = "earthflux_input_error")
  }
  range <- c(lower = min(reference) - max_difference,
             upper = max(reference) + max_difference)
  below <- !is.na(elevation) & elevation < range[["lower"]]
  excluded <- below | (!is.na(elevation) & elevation > range[["upper"]])
  list(
    excluded = excluded,
    below = below,
    range = range,
    flags = ef_flag_set(list(EF_H_TERRAIN_RULE_APPLIED = as.vector(excluded)),
                        scope = "cell")
  )
}

#' Reference elevations of the terrain rule
#'
#' The elevations over which the preset calibrates dT (decision M5-25,
#' amended on 2026-11-11): the cold and hot calibration points of a
#' preliminary anchor selection with the same criteria and without the
#' terrain rule, and, with one representative station (C1), the station,
#' which is the datum of Ts (decision M5-12) and the site of the forcing.
#' The final selection then runs on the cells the rule keeps; its anchors
#' lie inside the kept range by construction (each calibration point
#' aggregates kept cells, and the kept cells form one interval of
#' elevation). They may span a narrower range than the preliminary ones
#' (the percentiles of the criteria move with the cells removed); the
#' range is not recomputed from them, because a new selection on a new
#' range has no guaranteed fixed point: the preliminary range is kept and
#' the elevations of the final anchors are recorded.
#'
#' @param datum `NULL` or the elevation of the representative station.
#' @param select A function of the anchor QA matrix returning an
#'   `earthflux_anchors` object (the call of `ef_select_anchors()` of the
#'   chain).
#' @param qa Logical matrix: the strict anchor QA.
#' @return A list: `elevation` (named numeric \[m\]: `cold`, `hot` and,
#'   with a station, `station`) and `source` (character).
#' @noRd
workflow_terrain_reference <- function(datum, select, qa) {
  cp <- select(qa)$calibration_points
  z <- c(cold = cp$elevation[cp$type == "cold"],
         hot = cp$elevation[cp$type == "hot"])
  source <- paste0("cold and hot calibration points of a preliminary ",
                   "anchor selection without the terrain rule")
  if (!is.null(datum)) {
    z <- c(z, station = datum)
    source <- paste0(source, ", and the representative station (datum of ",
                     "Ts and site of the forcing)")
  }
  list(elevation = z, source = source)
}

#' Strict QA of the anchor candidates
#'
#' Decisions M5-10 / M5-17 / M5-24 (dev/specs/presets.md 4): a cell may
#' hold an anchor only if no `warning` or `critical` bit of the surface
#' stage, nor any bit of `exclude_codes` (`EF_SURF_LAI_ASSIGNED` in the
#' presets: LAI set by an option, not retrieved), is set in the words of
#' LST, albedo, NDVI, LAI and emissivity, every aggregated input has all its
#' sub-cells valid, the forcing at its overpass time is neither
#' extrapolated nor outside the hull or the domain of the fits (GWR bits 1,
#' 3, 6), and every input of the chain at the anchor is defined (elevation,
#' z_om, forcing, overpass time).
#'
#' @param st The surface state.
#' @param forcing Result of `workflow_forcing()`.
#' @param defined Logical per cell: every input of the chain defined.
#' @param exclude_codes Character. Surface codes that exclude a cell
#'   whatever their severity.
#' @return Logical per cell (no `NA`).
#' @noRd
workflow_anchor_qa <- function(st, forcing, defined,
                               exclude_codes = character(0)) {
  words <- terra::values(st$qa$flag_word, mat = TRUE)
  bits <- st$qa$flag_bits
  bad_codes <- union(bits$code[bits$severity %in% c("warning", "critical")],
                     intersect(exclude_codes, bits$code))
  ok <- defined
  for (l in paste0("flags_", c("lst", "albedo", "ndvi", "lai",
                               "emissivity"))) {
    if (!l %in% colnames(words)) next
    w <- as.integer(words[, l])
    ok <- ok & !is.na(w) & !workflow_word_has(w, bits, bad_codes)
  }
  vf <- terra::values(st$qa$valid_fraction, mat = TRUE)
  if (ncol(vf) > 0L) {
    ok <- ok & rowSums(is.na(vf) | vf < 1) == 0L
  }
  gwr <- c("EF_GWR_EXTRAPOLATION_COVARIATE", "EF_GWR_OUTSIDE_HULL",
           "EF_GWR_OUT_OF_DOMAIN")
  for (w in forcing$words) {
    ok <- ok & !is.na(w) & !workflow_word_has(w, forcing$flag_bits, gwr)
  }
  ok & !is.na(ok)
}

#' The METRIC chain of a preset on prepared inputs
#'
#' @param x Named list of cell values in terra cell order: `lst`, `albedo`
#'   (critical surface cells already `NA`), `ndvi`, `lai`, `emissivity`,
#'   `doy`, `utc_hour`, `lon`, `lat` (degrees), `elevation`, `etr_inst`,
#'   `etr_24`, `wind_speed_2m`, `anchor_qa` (logical) and `search_area`
#'   (`NULL` or a list of logical vectors).
#' @param preset An `earthflux_preset`.
#' @param grid The working grid.
#' @param scene Scene constants: `tau_elevation` (flat preset),
#'   `datum_elevation` (`NULL`: the elevation of the cold calibration
#'   point; with one station, its elevation, also a reference of the
#'   terrain rule) and `etr_source`.
#' @return A list with `layers` (named list of wide matrices), `objects`
#'   (the classed results of the core), `records` (cell records on terra
#'   cells per layer; `terrain` holds the record of the terrain rule),
#'   `evaluated` (codes), `zom_floor_applied` (count of the cells kept by
#'   the terrain rule and raised to the minimum z_om) and `terrain_rule`
#'   (`excluded` and `below`, logical in terra cell order; `method`,
#'   `reference_elevations`, `reference_source`,
#'   `max_elevation_difference`, `range` (kept elevations),
#'   `anchor_elevations` (final calibration points) and `anchors_in_range`).
#' @noRd
workflow_metric <- function(x, preset, grid, scene) {
  nr <- terra::nrow(grid)
  nc <- terra::ncol(grid)
  m <- function(v) workflow_matrix(v, nr, nc)
  deg <- pi / 180
  lst <- m(x$lst)
  albedo <- m(x$albedo)
  ndvi <- m(x$ndvi)
  lai <- m(x$lai)
  emissivity <- m(x$emissivity)
  elevation <- m(x$elevation)
  etr_inst <- m(x$etr_inst)
  etr_24 <- m(x$etr_24)
  wind <- m(x$wind_speed_2m)

  # Solar geometry at the overpass, flat projection (slope 0, RC-09) ----------
  geo <- ef_solar_geometry(doy = m(x$doy), utc_hour = m(x$utc_hour),
                           lat = m(x$lat) * deg, lon = m(x$lon) * deg,
                           slope = preset$radiation$slope, aspect = 0)
  pressure <- ef_air_pressure(elevation)

  # Roughness (with the minimum of the preset, M5-24) and wind at the
  # blending height ------------------------------------------------------------
  zom_obj <- ef_zom(lai = lai, method = preset$roughness$method)
  zf <- workflow_zom_floor(zom_obj$zom, preset$roughness$zom_min)
  zom <- zf$zom
  w <- preset$wind
  u_blend <- ef_blending_wind(wind, height = w$height,
                              zom_station = w$zom_station,
                              d_station = w$d_station,
                              blending_height = w$blending_height)

  # Anchors before Rn (incoming longwave from the cold anchor) -----------------
  defined <- !is.na(lst) & !is.na(albedo) & !is.na(ndvi) & !is.na(lai) &
    !is.na(emissivity) & !is.na(elevation) & !is.na(zom) &
    !is.na(u_blend) & !is.na(etr_inst) & !is.na(geo$cos_zenith)
  qa <- m(x$anchor_qa) & defined
  search <- if (is.null(x$search_area)) NULL else lapply(x$search_area, m)
  ext <- terra::ext(grid)
  a <- preset$anchors
  select <- function(qa) {
    ef_select_anchors(
      lst, ndvi, albedo, lai = lai, qa = qa, elevation = elevation,
      utc_hour = m(x$utc_hour), search_area = search, criteria = a$criteria,
      relax = a$relax, aggregate = a$aggregate,
      cell_size = terra::res(grid)[1L],
      origin = c(terra::xmin(ext), terra::ymax(ext)),
      crs = terra::crs(grid, proj = TRUE)
    )
  }

  # Terrain rule (M5-25): cells beyond the elevation range of the
  # calibration (anchors of a preliminary selection and the station) by
  # more than the limit hold no anchor and are not computed -----------------
  tr <- preset$terrain_rule
  ref <- workflow_terrain_reference(scene$datum_elevation, select, qa)
  rule <- workflow_terrain_rule(elevation, ref$elevation,
                                tr$max_elevation_difference)
  excluded <- rule$excluded
  anchors <- select(qa & !excluded)
  cp <- anchors$calibration_points
  final_z <- c(cold = cp$elevation[cp$type == "cold"],
               hot = cp$elevation[cp$type == "hot"])
  t_cold <- cp$lst[cp$type == "cold"]
  z_cold <- cp$elevation[cp$type == "cold"]
  # the selection used the LST of every cell (homogeneity windows); the
  # rest of the chain runs only on the cells the rule keeps
  drop <- function(v) {
    v[excluded] <- NA
    v
  }
  lst <- drop(lst)
  albedo <- drop(albedo)
  ndvi <- drop(ndvi)
  emissivity <- drop(emissivity)
  elevation <- drop(elevation)
  etr_inst <- drop(etr_inst)
  etr_24 <- drop(etr_24)
  zom <- drop(zom)
  u_blend <- drop(u_blend)
  pressure <- drop(pressure)

  # Shortwave: tau_sw from elevation (Eq. 11), Rs_in on the horizontal ---------
  r <- preset$radiation
  tau <- if (identical(r$tau_elevation, "pixel (elevation model)")) {
    ef_tau_sw(elevation = elevation, method = r$tau_method)
  } else {
    ef_tau_sw(elevation = scene$tau_elevation, method = r$tau_method)
  }
  rs <- ef_rs_in(cos_zenith = geo$cos_zenith,
                 cos_incidence = geo$cos_incidence,
                 inv_distance = geo$inv_distance, tau_beam = tau$total,
                 tau_diffuse = 0, slope = r$slope, method = r$rs_method)

  # Longwave: cold-anchor temperature, adjusted by elevation (Eq. 12-8) ------
  atm <- ef_atm_emissivity(tau$total)
  t_rl <- if (r$rl_in_lapse_rate == 0) {
    t_cold
  } else {
    t_cold + r$rl_in_lapse_rate * (z_cold - elevation)
  }
  rl_in <- ef_rl_in(temperature = t_rl, atm_emissivity = atm)
  rl_out <- ef_rl_out(lst, emissivity)
  rn <- ef_net_radiation(rs_in = rs$total, albedo = albedo, rl_in = rl_in,
                         rl_out = rl_out, emissivity = emissivity)
  g <- ef_g(rn, lst = lst, albedo = albedo, ndvi = ndvi,
            method = preset$soil_heat$method)

  # Boundary conditions and calibration of H -----------------------------------
  lambda <- ef_lambda(method = preset$lambda$method)
  anchors <- ef_anchor_conditions(
    anchors, rn = rn, g = g$g, etr_inst = etr_inst, lambda = lambda,
    etrf_cold = a$etrf_cold, etrf_hot = a$etrf_hot,
    reference = preset$et$reference, source = a$conditions_source,
    status = a$conditions_status, etr_source = scene$etr_source,
    zom = zom, u_blend = u_blend, pressure = pressure
  )
  sh <- preset$sensible_heat
  datum <- if (is.null(scene$datum_elevation)) z_cold else
    scene$datum_elevation
  cal <- ef_calibrate_h(
    anchors, control = sh$control, lapse_rate = sh$lapse_rate,
    datum_elevation = datum,
    pixels = list(lst = lst, elevation = elevation, zom = zom,
                  u_blend = u_blend, pressure = pressure, rn = rn, g = g$g)
  )

  # Latent heat and evapotranspiration -----------------------------------------
  le <- ef_latent_heat(rn, g$g, cal$pixels$h)
  et_inst <- ef_et_inst(le, lambda)
  etrf <- ef_etrf(et_inst, etr_inst, reference = preset$et$reference)
  eta <- ef_et_daily(etrf, etr_24, reference = preset$et$reference,
                     method = preset$et$method)
  # ETrF above the threshold of the preset (M5-30), flagged, unchanged
  em <- workflow_etrf_max(etrf, preset$et$etrf_max)

  # Flags of the core on terra cells, per layer ---------------------------------
  zu_flags <- ef_flags_combine(zf$flags)
  recs <- list(
    rs_in = c(workflow_cell_records(tau$flags, "rs_in", nr, nc),
              workflow_cell_records(rs$flags, "rs_in", nr, nc)),
    g = workflow_cell_records(g$flags, "g", nr, nc),
    zom = workflow_cell_records(c(zom_obj$flags, zu_flags$flags), "zom",
                                nr, nc),
    h = workflow_cell_records(cal$flags, "h", nr, nc),
    eta_24 = workflow_cell_records(eta$flags, "eta_24", nr, nc),
    etrf = workflow_cell_records(em$flags, "etrf", nr, nc),
    terrain = workflow_cell_records(rule$flags, "h", nr, nc)
  )
  evaluated <- unique(c(tau$provenance$flags_evaluated,
                        rs$provenance$flags_evaluated,
                        g$provenance$flags_evaluated,
                        zom_obj$provenance$flags_evaluated,
                        zu_flags$evaluated,
                        ef_flags_evaluated(rule$flags),
                        cal$provenance$flags_evaluated,
                        eta$provenance$flags_evaluated,
                        ef_flags_evaluated(em$flags)))

  layers <- list(
    eta_24 = eta$eta_24, etrf = etrf, et_inst = et_inst, le = le,
    h = cal$pixels$h, g = g$g, rn = rn, rah = cal$pixels$rah,
    dt = cal$pixels$dt, rs_in = rs$total, rl_in = rl_in, rl_out = rl_out,
    tau_sw = tau$total, zom = zom, u_blend = u_blend,
    u_star = cal$pixels$u_star, ts_datum = cal$pixels$ts_datum,
    air_density = cal$pixels$air_density, pressure = pressure,
    etr_inst = etr_inst, etr_24 = etr_24
  )
  list(
    layers = layers,
    objects = list(solar_geometry = geo, tau_sw = tau, rs_in = rs, g = g,
                   zom = zom_obj, anchors = anchors, h_calibration = cal,
                   eta_24 = eta, lambda = lambda),
    records = recs,
    evaluated = evaluated,
    t_rl = c(t_cold = t_cold, z_cold = z_cold),
    datum_elevation = datum,
    zom_floor_applied = sum(zf$floored & !excluded),
    terrain_rule = list(excluded = workflow_cells(excluded, nr * nc),
                        below = workflow_cells(rule$below, nr * nc),
                        method = tr$method,
                        reference_elevations = ref$elevation,
                        reference_source = ref$source,
                        max_elevation_difference =
                          tr$max_elevation_difference,
                        range = rule$range,
                        anchor_elevations = final_z,
                        anchors_in_range =
                          all(final_z >= rule$range[["lower"]] &
                                final_z <= rule$range[["upper"]]))
  )
}
