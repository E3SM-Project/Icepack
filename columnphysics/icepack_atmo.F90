!=======================================================================

! Atmospheric boundary interface (stability based flux calculations)

! author: Elizabeth C. Hunke, LANL
!
! 2003: Vectorized by Clifford Chen (Fujitsu) and William Lipscomb
! 2004: Block structure added by William Lipscomb
! 2006: Converted to free source form (F90) by Elizabeth Hunke
! 2013: Form drag routine added (neutral_drag_coeffs) by David Schroeder
! 2014: Adjusted form drag and added high frequency coupling by Andrew Roberts

      module icepack_atmo

      use icepack_kinds
      use icepack_parameters, only: c0, c1, c2, c4, c5, c8, c10
      use icepack_parameters, only: c16, c20, p001, p01, p2, p4, p5, p75, puny
      use icepack_parameters, only: senscoef, latncoef
      use icepack_parameters, only: cp_wv, cp_air, iceruf, zref, qqqice, TTTice, qqqocn, TTTocn
      use icepack_parameters, only: Lsub, Lvap, vonkar, Tffresh, zvir, gravit
      use icepack_parameters, only: pih, dragio, rhoi, rhos, rhow
      use icepack_parameters, only: atmbndy, calc_strair, formdrag
      use icepack_parameters, only: icepack_chkoptargflag
      use icepack_tracers, only: ncat, n_iso
      use icepack_tracers, only: tr_iso
      use icepack_warnings, only: warnstr, icepack_warnings_add
      use icepack_warnings, only: icepack_warnings_setabort, icepack_warnings_aborted

      implicit none

      private
      public :: neutral_drag_coeffs, &
                icepack_atm_boundary

!=======================================================================

      contains

!=======================================================================

! Compute coefficients for atm/ice fluxes, stress, and reference
! temperature and humidity. NOTE:
! (1) All fluxes are positive downward,
! (2) Here, tstar = (WT)/U*, and qstar = (WQ)/U*,
! (3a) wind speeds should all be above a minimum speed (eg. 1.0 m/s).
!
! ASSUME:
!  The saturation humidity of air at T(K): qsat(T)  (kg/m**3)
!
! Code originally based on CSM1

      subroutine atmo_boundary_layer (sfctype,            &
                                      calc_strair, formdrag, &
                                      Tsf,      potT,     &
                                      uatm,     vatm,     &
                                      wind,     zlvl,     &
                                      Qa,       rhoa,     &
                                      strx,     stry,     &
                                      Tref,     Qref,     &
                                      delt,     delq,     &
                                      lhcoef,   shcoef,   &
                                      Cdn_atm,            &
                                      Cdn_atm_ratio_n,    &
                                      Qa_iso,   Qref_iso, &
                                      uvel,     vvel,     &
                                      Uref,     zlvs      )

      use icepack_parameters, only: highfreq, natmiter, atmiter_conv
      use icepack_parameters, only: use_ice_atm_flux_reg, ice_atm_flux_eps, ice_atm_flux_damping

      character (len=3), intent(in) :: &
         sfctype      ! ice or ocean

      logical (kind=log_kind), intent(in) :: &
         calc_strair, &  ! if true, calculate wind stress components
         formdrag        ! if true, calculate form drag

      real (kind=dbl_kind), intent(in) :: &
         Tsf      , & ! surface temperature of ice or ocean
         potT     , & ! air potential temperature  (K)
         uatm     , & ! x-direction wind speed (m/s)
         vatm     , & ! y-direction wind speed (m/s)
         wind     , & ! wind speed (m/s)
         zlvl     , & ! atm level height (m)
         Qa       , & ! specific humidity (kg/kg)
         rhoa         ! air density (kg/m^3)

      real (kind=dbl_kind), intent(inout) :: &
         Cdn_atm      ! neutral drag coefficient

      real (kind=dbl_kind), intent(inout) :: &
         Cdn_atm_ratio_n ! ratio drag coeff / neutral drag coeff

      real (kind=dbl_kind), intent(inout) :: &
         strx     , & ! x surface stress (N)
         stry         ! y surface stress (N)

      real (kind=dbl_kind), intent(inout) :: &
         Tref     , & ! reference height temperature  (K)
         Qref     , & ! reference height specific humidity (kg/kg)
         delt     , & ! potential T difference   (K)
         delq     , & ! humidity difference      (kg/kg)
         shcoef   , & ! transfer coefficient for sensible heat
         lhcoef       ! transfer coefficient for latent heat

      real (kind=dbl_kind), intent(in), dimension(:), optional :: &
         Qa_iso       ! specific isotopic humidity (kg/kg)

      real (kind=dbl_kind), intent(inout), dimension(:), optional :: &
         Qref_iso     ! reference specific isotopic humidity (kg/kg)

      real (kind=dbl_kind), intent(in) :: &
         uvel     , & ! x-direction ice speed (m/s)
         vvel         ! y-direction ice speed (m/s)

      real (kind=dbl_kind), intent(out) :: &
         Uref         ! reference height wind speed (m/s)

      real (kind=dbl_kind), intent(in), optional :: &
         zlvs        ! atm level height (scalar quantities) (m)

      ! local variables

      logical (kind=log_kind) :: &
         use_stability_limiter     , & ! if true, apply stability limiter
         use_full_residual         , & ! if true, use full residual for convergence check
         use_ice_atm_flux_reg_tmp  , & ! if true, apply ice-atmosphere flux regularization
         abort_on_nonconvergence   , & ! if true, abort when the iteration limit is reached
         converged                 , & ! if true, the iteration has converged
         near_zero                     ! if true, near-zero solution detected

      real (kind=dbl_kind), parameter :: &
         ustar_tiny = 1.e-3_dbl_kind, &
         tstar_tiny = 1.e-5_dbl_kind, &
         qstar_tiny = 1.e-8_dbl_kind, &
         flux_coeff_tiny = 2.e-3_dbl_kind

      integer (kind=int_kind) :: &
         n             , & ! isotope index
         natmiter_tmp      ! temporary variable for atmospheric iteration count

      real (kind=dbl_kind) :: &
         TsfK  , & ! surface temperature in Kelvin (K)
         tau   , & ! stress at zlvl
         fac   , & ! interpolation factor
         al2   , & ! ln(z10   /zTrf)
         psix2 , & ! stability function at zTrf   (heat and water)
         ssq   , & ! sat surface humidity     (kg/kg)
         qqq   , & ! for qsat, dqsfcdt
         TTT   , & ! for qsat, dqsfcdt
         qsat  , & ! the saturation humidity of air (kg/m^3)
         Lheat , & ! Lvap or Lsub, depending on surface type
         umin      ! minimum wind speed (m/s)

      real (kind=dbl_kind) :: &
         ustar , & ! ustar (m/s)
         tstar , & ! tstar
         qstar , & ! qstar
         ratio , & ! ratio
         rdn   , & ! sqrt of neutral exchange coefficient (momentum)
         rd    , & ! sqrt of exchange coefficient (momentum)
         re    , & ! sqrt of exchange coefficient (water)
         rh    , & ! sqrt of exchange coefficient (heat)
         vmag  , & ! surface wind magnitude   (m/s)
         alzm  , & ! ln(zlvl  /z10)
         alzs  , & ! ln(zlvs  /z10) (if zlvs present)
         thva  , & ! virtual temperature      (K)
         cp    , & ! specific heat of moist air
         hols  , & ! H (at zlvs  ) over L (if zlvs present)
         stable, & ! stability factor
         cpvir , & ! defined as cp_wv/cp_air - 1.
         psixh     ! stability function at zlvl (at zlvs if present) (heat and water)

      real (kind=dbl_kind), parameter :: &
         zTrf  = c2     ! reference height for air temp (m)

      character(len=*),parameter :: subname='(atmo_boundary_layer)'

      al2 = log(zref/zTrf)

      !------------------------------------------------------------
      ! Initialize
      !------------------------------------------------------------

      cpvir = cp_wv/cp_air-c1   ! defined as cp_wv/cp_air - 1.

      if (highfreq) then
       umin  = p5 ! minumum allowable wind-ice speed difference of 0.5 m/s
      else
       umin  = c1 ! minumum allowable wind speed of 1m/s
      endif

      Tref = c0
      Qref = c0
      Uref = c0
      delt = c0
      delq = c0
      shcoef = c0
      lhcoef = c0

      !------------------------------------------------------------
      ! Compute turbulent flux coefficients, wind stress, and
      ! reference temperature and humidity.
      !------------------------------------------------------------

      !------------------------------------------------------------
      ! define variables that depend on surface type
      !------------------------------------------------------------

      if (sfctype(1:3)=='ice') then

         qqq   = qqqice          ! for qsat
         TTT   = TTTice          ! for qsat
         Lheat = Lsub            ! ice to vapor

            if (highfreq) then
               vmag = max(umin, sqrt( (uatm-uvel)**2 + &
                                      (vatm-vvel)**2) )
            else
               vmag = max(umin, wind)
            endif

            if (formdrag .and. Cdn_atm > puny) then
               rdn = sqrt(Cdn_atm)
            else
               rdn  = vonkar/log(zref/iceruf) ! neutral coefficient
               Cdn_atm = rdn * rdn
            endif

      elseif (sfctype(1:3)=='ocn') then

         qqq   = qqqocn
         TTT   = TTTocn
         Lheat = Lvap           ! liquid to vapor
         vmag = max(umin, wind)
         rdn  = sqrt(0.0027_dbl_kind/vmag &
              + .000142_dbl_kind + .0000764_dbl_kind*vmag)

      endif   ! sfctype

      !------------------------------------------------------------
      ! define some more needed variables
      !------------------------------------------------------------

      TsfK = Tsf + Tffresh     ! surface temp (K)
      delt = potT - TsfK       ! pot temp diff (K)
      qsat = qqq * exp(-TTT/TsfK)   ! saturation humidity (kg/m^3)
      ssq  = qsat / rhoa       ! sat surf hum (kg/kg)

      thva = potT * (c1 + zvir * Qa) ! virtual pot temp (K)
      delq = Qa - ssq          ! spec hum dif (kg/kg)
      alzm = log(zlvl/zref)
      if (present(zlvs)) then
         alzs = log(zlvs/zref)
      else
         alzs = alzm
      endif
      cp   = cp_air*(c1 + cpvir*ssq)

      if (.not. use_ice_atm_flux_reg) then ! the original flux scheme
         use_stability_limiter = .true.
         use_full_residual = .false.
         abort_on_nonconvergence = .false.
         call flux_iteration_with_stability(use_stability_limiter, &
                                            use_full_residual, &
                                            use_ice_atm_flux_reg, &
                                            abort_on_nonconvergence, &
                                            natmiter, &
                                            ustar, tstar, qstar, &
                                            rd, rh, re, &
                                            hols, psixh, stable, &
                                            converged, near_zero)
      else  ! the revised flux scheme
         ! first pass of the iteration WITHOUT stability limiter and WITHOUT regularization,
         ! tried with only a small number of iterations. This is sufficient for almost all
         ! cases to converge to a non-trivial flux.
         !------------------------------------------------------------
         use_stability_limiter = .false.
         use_ice_atm_flux_reg_tmp = .false.
         use_full_residual = .true.
         abort_on_nonconvergence = .false.
         converged = .false.
         near_zero = .false.
         natmiter_tmp = 10
         call flux_iteration_with_stability(use_stability_limiter, &
                                            use_full_residual, &
                                            use_ice_atm_flux_reg_tmp, &
                                            abort_on_nonconvergence, &
                                            natmiter_tmp, &
                                            ustar, tstar, qstar, &
                                            rd, rh, re, &
                                            hols, psixh, stable, &
                                            converged, near_zero)
         if (icepack_warnings_aborted(subname)) return

         ! Next, check if the computed scaling parameters are not converged. At the default
         ! tolerance of 1e-2 for the regularized scheme, this typically means oscillations are
         ! present in the iteration. Thus, take a second pass with just regularization enabled.
         if (.not. converged) then
            use_stability_limiter = .false.
            use_ice_atm_flux_reg_tmp = .true.
            use_full_residual = .true.
            abort_on_nonconvergence = .false.
            converged = .false.
            near_zero = .false.
            call flux_iteration_with_stability(use_stability_limiter, &
                                               use_full_residual, &
                                               use_ice_atm_flux_reg_tmp, &
                                               abort_on_nonconvergence, &
                                               natmiter, &
                                               ustar, tstar, qstar, &
                                               rd, rh, re, &
                                               hols, psixh, stable, &
                                               converged, near_zero)
            if (icepack_warnings_aborted(subname)) return
            if (.not. converged .and. .not. near_zero) then
               write(warnstr,*) 'wind speed: ', vmag
               call icepack_warnings_add(warnstr)
               write(warnstr,*) 'temperature difference: ', delt
               call icepack_warnings_add(warnstr)
               write(warnstr,*) 'humidity difference: ', delq
               call icepack_warnings_add(warnstr)
               write(warnstr,*) 'ustar, tstar, qstar: ', ustar, tstar, qstar
               call icepack_warnings_add(warnstr)
               write(warnstr,*) 'convergence tolerance: ', atmiter_conv
               call icepack_warnings_add(warnstr)
               write(warnstr,*) 'max iterations: ', natmiter
               call icepack_warnings_add(warnstr)
               write(warnstr,*) 'damping factor: ', ice_atm_flux_damping
               call icepack_warnings_add(warnstr)
               call icepack_warnings_add('atmo_boundary_layer: second flux pass did not converge')
               call icepack_warnings_setabort(.true.,__FILE__,__LINE__)
               return
            endif

            ! Finally, check if the regularized solution is near zero while forcing inputs are
            ! non-zero. If so, do one final pass because the system of equations likely has no
            ! non-trivial solution.
            !
            ! The convergence and near-zero checks must be done in separate steps because oscillations
            ! in the iteration can mask near-zero behavior until resolved. Conversely, the stability limiter
            ! only be applied when absolutely necessary because its use when the solution is not near-zero can
            ! introduce spurious solutions.
            if (near_zero) then
               use_stability_limiter = .true.
               use_ice_atm_flux_reg_tmp = .true.
               use_full_residual = .true.
               abort_on_nonconvergence = .true.
               converged = .false.
               near_zero = .false.
               call flux_iteration_with_stability(use_stability_limiter, &
                                                use_full_residual, &
                                                use_ice_atm_flux_reg_tmp, &
                                                abort_on_nonconvergence, &
                                                natmiter, &
                                                ustar, tstar, qstar, &
                                                rd, rh, re, &
                                                hols, psixh, stable, &
                                                converged, near_zero)
            endif
         ! If the first pass is near zero, try stability limiter without regularization.
         else if (near_zero) then
            use_stability_limiter = .true.
            use_ice_atm_flux_reg_tmp = .false.
            use_full_residual = .true.
            abort_on_nonconvergence = .true.
            converged = .false.
            near_zero = .false.
            call flux_iteration_with_stability(use_stability_limiter, &
                                             use_full_residual, &
                                             use_ice_atm_flux_reg_tmp, &
                                             abort_on_nonconvergence, &
                                             natmiter, &
                                             ustar, tstar, qstar, &
                                             rd, rh, re, &
                                             hols, psixh, stable, &
                                             converged, near_zero)
         endif

         if (icepack_warnings_aborted(subname)) return

         ! Abort if the final pass is near-zero with non-zero forcing.
         if (near_zero) then
            write(warnstr,*) 'wind speed: ', vmag
            call icepack_warnings_add(warnstr)
            write(warnstr,*) 'temperature difference: ', delt
            call icepack_warnings_add(warnstr)
            write(warnstr,*) 'humidity difference: ', delq
            call icepack_warnings_add(warnstr)
            write(warnstr,*) 'ustar, tstar, qstar: ', ustar, tstar, qstar
            call icepack_warnings_add(warnstr)
            write(warnstr,*) 'rd, rh, re: ', rd, rh, re
            call icepack_warnings_add(warnstr)
            call icepack_warnings_add('atmo_boundary_layer: near-zero flux response after final pass')
            call icepack_warnings_setabort(.true.,__FILE__,__LINE__)
            return
         endif
      endif

      if (calc_strair) then

         ! initialize
         strx = c0
         stry = c0

         if (highfreq .and. sfctype(1:3)=='ice') then

            !------------------------------------------------------------
            ! momentum flux for high frequency coupling (RASM/CESM)
            !------------------------------------------------------------
            ! tau = rhoa * rd * rd
            ! strx = tau * |Uatm-U| * (uatm-u)
            ! stry = tau * |Uatm-U| * (vatm-v)
            !------------------------------------------------------------

            tau = rhoa * rd * rd ! not the stress at zlvl

            ! high frequency momentum coupling following Roberts et al. (2014)
            strx = tau * sqrt((uatm-uvel)**2 + (vatm-vvel)**2) * (uatm-uvel)
            stry = tau * sqrt((uatm-uvel)**2 + (vatm-vvel)**2) * (vatm-vvel)

         else

            !------------------------------------------------------------
            ! momentum flux
            !------------------------------------------------------------
            ! tau = rhoa * ustar * ustar
            ! strx = tau * uatm / vmag
            ! stry = tau * vatm / vmag
            !------------------------------------------------------------

            tau = rhoa * ustar * rd ! not the stress at zlvl
            strx = tau * uatm
            stry = tau * vatm

         endif

         Cdn_atm_ratio_n = rd * rd / rdn / rdn

      endif                     ! calc_strair

      !------------------------------------------------------------
      ! coefficients for turbulent flux calculation
      !------------------------------------------------------------
      ! add windless coefficient for sensible heat flux
      ! as in Jordan et al (JGR, 1999)
      !------------------------------------------------------------

      if (trim(atmbndy) == 'mixed') then
         !- Use constant coefficients for sensible and latent heat fluxes
         !    similar to atmo_boundary_const but using vmag instead of wind
         shcoef = senscoef*cp_air*rhoa*vmag
         lhcoef = latncoef*Lheat *rhoa*vmag
      else ! 'similarity'
         !- Monin-Obukhov similarity theory for boundary layer
         shcoef = rhoa * ustar * cp * rh + c1
         lhcoef = rhoa * ustar * Lheat  * re
      endif

      !------------------------------------------------------------
      ! Compute diagnostics: 2m ref T, Q, U
      !------------------------------------------------------------

      hols  = hols*zTrf/zlvl
      psix2 = -c5*hols*stable + (c1-stable)*psi_scalar_unstable(hols)
      fac   = (rh/vonkar) &
            * (alzs + al2 - psixh + psix2)
      Tref  = potT - delt*fac
      Tref  = Tref - p01*zTrf ! pot temp to temp correction
      fac   = (re/vonkar) &
            * (alzs + al2 - psixh + psix2)
      Qref  = Qa - delq*fac

      if (highfreq .and. sfctype(1:3)=='ice') then
         Uref = sqrt((uatm-uvel)**2 + (vatm-vvel)**2) * rd / rdn
      else
         Uref = vmag * rd / rdn
      endif

      if (tr_iso .and. sfctype(1:3)=='ice') then
         Qref_iso(:) = c0
         do n = 1, n_iso
            ratio = c0
            if (Qa_iso(2) > puny) ratio = Qa_iso(n)/Qa_iso(2)
            Qref_iso(n) = Qa_iso(n) - ratio*delq*fac
         enddo
      endif

!=======================================================================

      contains

!=======================================================================

      subroutine flux_iteration_with_stability(use_stability_limiter, &
                                               use_full_residual, &
                                               use_ice_atm_flux_reg_tmp, &
                                               abort_on_nonconvergence, &
                                               natmiter_tmp, ustar, tstar, &
                                               qstar, rd, rh, re, &
                                               hols_out, psixh_out, stable_out, &
                                               converged, near_zero)
      ! Perform fixed point iteration to solve for atmospheric flux scaling parameters.
      ! This subroutine implements the fixed point iteration with optional stability limiter.

      logical (kind=log_kind), intent(inout) :: &
         converged           , & ! indicates if iteration converged
         near_zero               ! indicates if any variable is near zero

      logical (kind=log_kind), intent(in) :: &
         use_stability_limiter     , & ! if true, use stability limiter in compute_stability_parameter
         use_full_residual         , & ! if true, use full residual in iteration
         use_ice_atm_flux_reg_tmp  , & ! if true, use ice-atmosphere flux regularization
         abort_on_nonconvergence       ! if true, diagnose and abort at the iteration limit

      integer (kind=int_kind), intent(in) :: &
         natmiter_tmp           ! number of atmospheric iterations

      real (kind=dbl_kind), intent(inout) :: &
         ustar, &               ! turbulent scale for momentum (m/s)
         tstar, &               ! turbulent scale for temperature (K)
         qstar, &               ! turbulent scale for humidity (kg/kg)
         rd, &                  ! sqrt of exchange coefficient (momentum)
         rh, &                  ! sqrt of exchange coefficient (heat)
         re                     ! sqrt of exchange coefficient (water)

      real (kind=dbl_kind), intent(out) :: &
         hols_out, &            ! stability parameter at scalar level (for Tref/Qref)
         psixh_out, &           ! stability function at scalar level (for Tref/Qref)
         stable_out             ! stability factor (for psix2 calculation)

      ! Local variables
      integer (kind=int_kind) :: k ! iteration index
      real (kind=dbl_kind) :: &
         ustar_prev, & ! previous momentum scale (m/s)
         tstar_prev, & ! previous temperature scale (K)
         qstar_prev, & ! previous specific humidity scale (kg/kg)
         ustar_next, & ! undamped momentum scale for regularized convergence check (m/s)
         tstar_next, & ! undamped temperature scale for regularized convergence check (K)
         qstar_next, & ! undamped specific humidity scale for regularized convergence check (kg/kg)
         holm,       & ! H (at zlvl) over L
         hols,       & ! H (at zlvs) over L (if zlvs present)
         psimh,      & ! stability function at zlvl (momentum)
         psixh,      & ! stability function at zlvs (scalar)
         stable,     & ! stability factor
         rhn,        & ! sqrt of neutral exchange coefficient (heat)
         ren           ! sqrt of neutral exchange coefficient (water)

      character(len=*),parameter :: subname='(flux_iteration_with_stability)'

      !------------------------------------------------------------
      ! first estimate of Z/L and ustar, tstar and qstar
      !------------------------------------------------------------

      ! neutral coefficients, z/L = 0.0
      rhn = rdn
      ren = rdn

      ! ustar,tstar,qstar
      ustar = rdn * vmag
      tstar = rhn * delt
      qstar = ren * delq

      !------------------------------------------------------------
      ! iterate to converge on Z/L, ustar, tstar and qstar
      !------------------------------------------------------------

      if (use_full_residual) then
         ! When regularization is active, damping is used to improve convergence of flux
         ! iteration. This requires keeping track of the previous iterate x_n (i.e. _prev) as
         ! well as the function evaluation f(x_n) (i.e. _next) in order to compute the residuals.
         ustar_prev = ustar
         tstar_prev = tstar
         qstar_prev = qstar
         ustar_next = c2 * ustar
         tstar_next = c2 * tstar
         qstar_next = c2 * qstar
      else
         ! When regularization is not active, we only need to keep track of x_n (i.e. ustar_prev)
         ! and the next iterate (i.e. ustar). Since no damping is used, x_{n+1} = f(x_n) and
         ! we don't need to store the function evaluation separately to compute the residual.
         ustar_prev = c2 * ustar
      endif

      k = 1
      do
         if (use_full_residual) then
            ! Use the full residual corresponding to the entire system of three equations.
            if (.not. (sqrt(((ustar_next - ustar_prev)/(abs(ustar_prev) + ustar_tiny))**2 + &
                           ((tstar_next - tstar_prev)/(abs(tstar_prev) + tstar_tiny))**2 + &
                           ((qstar_next - qstar_prev)/(abs(qstar_prev) + qstar_tiny))**2) > atmiter_conv)) then
               converged = .true.
               exit
            endif

            ! Diagnose convergence failures only when requested by the caller.
            if (k > natmiter_tmp) then
               if (abort_on_nonconvergence) then
                  write(warnstr,*) 'wind speed: ', vmag
                  call icepack_warnings_add(warnstr)
                  write(warnstr,*) 'air temp: ', potT
                  call icepack_warnings_add(warnstr)
                  write(warnstr,*) 'surface temp: ', TsfK
                  call icepack_warnings_add(warnstr)
                  write(warnstr,*) 'level height: ', zlvl
                  call icepack_warnings_add(warnstr)
                  write(warnstr,*) 'air humidity: ', Qa
                  call icepack_warnings_add(warnstr)
                  write(warnstr,*) 'surface humidity: ', ssq
                  call icepack_warnings_add(warnstr)
                  write(warnstr,*) 'ustar: ', ustar
                  call icepack_warnings_add(warnstr)
                  write(warnstr,*) 'tstar: ', tstar
                  call icepack_warnings_add(warnstr)
                  write(warnstr,*) 'qstar: ', qstar
                  call icepack_warnings_add(warnstr)
                  write(warnstr,*) 'ustar residual: ', &
                     (ustar_next - ustar_prev)/(abs(ustar_prev) + ustar_tiny)
                  call icepack_warnings_add(warnstr)
                  write(warnstr,*) 'tstar residual: ', &
                     (tstar_next - tstar_prev)/(abs(tstar_prev) + tstar_tiny)
                  call icepack_warnings_add(warnstr)
                  write(warnstr,*) 'qstar residual: ', &
                     (qstar_next - qstar_prev)/(abs(qstar_prev) + qstar_tiny)
                  call icepack_warnings_add(warnstr)
                  write(warnstr,*) 'convergence tolerance: ', atmiter_conv
                  call icepack_warnings_add(warnstr)
                  write(warnstr,*) 'max iterations: ', natmiter_tmp
                  call icepack_warnings_add(warnstr)
                  write(warnstr,*) 'regularization enabled: ', use_ice_atm_flux_reg_tmp
                  call icepack_warnings_add(warnstr)
                  write(warnstr,*) 'regularization width: ', ice_atm_flux_eps
                  call icepack_warnings_add(warnstr)
                  write(warnstr,*) 'damping factor: ', ice_atm_flux_damping
                  call icepack_warnings_add(warnstr)
                  call icepack_warnings_add('atmo_boundary_layer: flux iteration did not converge')
                  call icepack_warnings_setabort(.true.,__FILE__,__LINE__)
                  exit
               else
                  ! The short probe exits silently when it reaches its iteration limit.
                  exit
               endif
            endif
         else
            ! When regularization is not active, only the residual for ustar is considered as
            ! has been done in E3SMv3 and prior.
            if (.not. (abs(ustar - ustar_prev)/ustar > atmiter_conv)) then
               converged = .true.
               exit
            endif
            if (k > natmiter) exit
         endif
         k = k + 1
         ustar_prev = ustar
         if (use_full_residual) then
            ! Convergence check when regularization is active requires previous iterates of all
            ! unknowns to be stored.
            tstar_prev = tstar
            qstar_prev = qstar
         endif

         ! compute stability & evaluate all stability functions
         holm = compute_stability_parameter(zlvl , thva , &
                                          ustar, tstar, &
                                          qstar, Qa, &
                                          use_stability_limiter)
         if (present(zlvs)) then
            hols = compute_stability_parameter(zlvs , thva , &
                                             ustar, tstar, &
                                             qstar, Qa, &
                                             use_stability_limiter)
         else
            hols = holm
         endif

         call compute_stability_function('momentum', holm, stable, psimh, use_ice_atm_flux_reg_tmp, &
                                         ice_atm_flux_eps)
         call compute_stability_function('scalar'  , hols, stable, psixh, use_ice_atm_flux_reg_tmp, &
                                         ice_atm_flux_eps)

         ! shift all coeffs to measurement height and stability
         rd = rdn / (c1+rdn/vonkar*(alzm-psimh))
         rh = rhn / (c1+rhn/vonkar*(alzs-psixh))
         re = ren / (c1+ren/vonkar*(alzs-psixh))

         ! update ustar, tstar, qstar using updated, shifted coeffs
         if (use_ice_atm_flux_reg_tmp) then
            ! When regularization is active, damping is needed to ensure convergence. This damping
            ! takes the form x_{n+1} = alpha * f(x_n) + (1 - alpha) * x_n, where alpha is the
            ! damping factor.
            ustar = ice_atm_flux_damping * rd * vmag + (c1 - ice_atm_flux_damping) * ustar_prev
            tstar = ice_atm_flux_damping * rh * delt + (c1 - ice_atm_flux_damping) * tstar_prev
            qstar = ice_atm_flux_damping * re * delq + (c1 - ice_atm_flux_damping) * qstar_prev

            if (use_full_residual) then
               ! Store the function evaluation f(x_n) for the convergence check.
               ustar_next = rd * vmag
               tstar_next = rh * delt
               qstar_next = re * delq
            endif
         else
            ! When regularization is not active, no damping is applied, i.e. x_{n+1} = f(x_n).
            ustar = rd * vmag
            tstar = rh * delt
            qstar = re * delq

            if (use_full_residual) then
               ustar_next = ustar
               tstar_next = tstar
               qstar_next = qstar
            endif
         endif

         ! If regularization is enabled without the stability limiter active, catch near-zero solutions
         ! early to prevent unnecessarily large number of iterations. We check the ratio of the scalaing
         ! parameters to their forcing inputs (i.e. rd, rh, and re). For rh and re, we must also check
         ! that the forcing is not excessively small (not necessary for rd since vmag is limited from below).
         if (use_ice_atm_flux_reg_tmp .and. .not. use_stability_limiter .and. &
             (abs(rd) < flux_coeff_tiny .or. &
              (abs(delt) > tstar_tiny/flux_coeff_tiny .and. abs(rh) < flux_coeff_tiny) .or. &
              (abs(delq) > qstar_tiny/flux_coeff_tiny .and. abs(re) < flux_coeff_tiny))) then
            near_zero = .true.
            exit
         endif

      enddo                     ! end iteration

      ! Final near zero check.
      if (use_ice_atm_flux_reg) then
         if (abs(rd) < flux_coeff_tiny .or. &
             (abs(delt) > tstar_tiny/flux_coeff_tiny .and. abs(rh) < flux_coeff_tiny) .or. &
             (abs(delq) > qstar_tiny/flux_coeff_tiny .and. abs(re) < flux_coeff_tiny)) then
            near_zero = .true.
         endif
      endif

      ! Return stability parameters needed for Tref/Qref calculation
      hols_out = hols
      psixh_out = psixh
      stable_out = stable

      end subroutine flux_iteration_with_stability

      end subroutine atmo_boundary_layer

!=======================================================================

! Compute coefficients for atm/ice fluxes, stress
! NOTE: \\
! (1) all fluxes are positive downward,  \\
! (2) reference temperature and humidity are NOT computed

      subroutine atmo_boundary_const (sfctype,  calc_strair, &
                                      uatm,     vatm,     &
                                      wind,     rhoa,     &
                                      strx,     stry,     &
                                      Tsf,      potT,     &
                                      Qa,                 &
                                      delt,     delq,     &
                                      lhcoef,   shcoef    )

      character (len=3), intent(in) :: &
         sfctype      ! ice or ocean

      logical (kind=log_kind), intent(in) :: &
         calc_strair  ! if true, calculate wind stress components

      real (kind=dbl_kind), intent(in) :: &
         Tsf      , & ! surface temperature of ice or ocean
         potT     , & ! air potential temperature  (K)
         Qa       , & ! specific humidity (kg/kg)
         uatm     , & ! x-direction wind speed (m/s)
         vatm     , & ! y-direction wind speed (m/s)
         wind     , & ! wind speed (m/s)
         rhoa         ! air density (kg/m^3)

      real (kind=dbl_kind), intent(inout):: &
         strx     , & ! x surface stress (N)
         stry         ! y surface stress (N)

      real (kind=dbl_kind), intent(out):: &
         delt     , & ! potential T difference   (K)
         delq     , & ! humidity difference      (kg/kg)
         shcoef   , & ! transfer coefficient for sensible heat
         lhcoef       ! transfer coefficient for latent heat

       ! local variables

      real (kind=dbl_kind) :: &
         TsfK, & ! surface temperature in Kelvin (K)
         qsat, & ! the saturation humidity of air (kg/m^3)
         ssq , & ! sat surface humidity     (kg/kg)
         tau, &  ! stress at zlvl
         Lheat   ! Lvap or Lsub, depending on surface type

      character(len=*),parameter :: subname='(atmo_boundary_const)'

      !------------------------------------------------------------
      ! Initialize
      !------------------------------------------------------------

      delt = c0
      delq = c0
      shcoef = c0
      lhcoef = c0

      if (calc_strair) then

         strx = c0
         stry = c0

      !------------------------------------------------------------
      ! momentum flux
      !------------------------------------------------------------
         tau = rhoa * 0.0012_dbl_kind * wind
!AOMIP         tau = rhoa * (1.10_dbl_kind + c4*p01*wind) &
!AOMIP                         * wind * p001
         strx = tau * uatm
         stry = tau * vatm

      endif                     ! calc_strair

      !------------------------------------------------------------
      ! define variables that depend on surface type
      !------------------------------------------------------------

      if (sfctype(1:3)=='ice') then
         Lheat = Lsub           ! ice to vapor
      elseif (sfctype(1:3)=='ocn') then
         Lheat = Lvap           ! liquid to vapor
      endif   ! sfctype

      !------------------------------------------------------------
      ! potential temperature and specific humidity differences
      !------------------------------------------------------------

      TsfK     = Tsf + Tffresh    ! surface temp (K)
      qsat     = qqqocn * exp(-TTTocn/TsfK) ! sat humidity (kg/m^3)
      ssq      = qsat / rhoa      ! sat surf hum (kg/kg)

      delt= potT - TsfK      ! pot temp diff (K)
      delq= Qa - ssq         ! spec hum dif (kg/kg)

      !------------------------------------------------------------
      ! coefficients for turbulent flux calculation
      !------------------------------------------------------------

      shcoef = senscoef*cp_air*rhoa*wind
      lhcoef = latncoef*Lheat *rhoa*wind

      end subroutine atmo_boundary_const

!=======================================================================

! Neutral drag coefficients for ocean and atmosphere also compute the
! intermediate necessary variables ridge height, distance, floe size
! based upon Tsamados et al. (2014), JPO, DOI: 10.1175/JPO-D-13-0215.1.
! Places where the code varies from the paper are commented.
!
! authors: Michel Tsamados, CPOM
!          David Schroeder, CPOM
!
! changes: Andrew Roberts, NPS (RASM/CESM coupling and documentation)

      subroutine neutral_drag_coeffs (apondn,               &
                                      alvl,     vlvl,     &
                                      aice,     vice,     &
                                      vsno,     aicen,    &
                                      vicen, &
                                      Cdn_ocn,  Cdn_ocn_skin,    &
                                      Cdn_ocn_floe, Cdn_ocn_keel,&
                                      Cdn_atm,  Cdn_atm_skin,    &
                                      Cdn_atm_floe, Cdn_atm_pond,&
                                      Cdn_atm_rdg, hfreebd,      &
                                      hdraft,   hridge,          &
                                      distrdg,  hkeel,           &
                                      dkeel,    lfloe,           &
                                      dfloe)

      use icepack_tracers, only: tr_pond

      real (kind=dbl_kind), dimension (:), intent(in) :: &
         apondn   ,& ! melt pond fraction of sea ice category
         alvl     ,& ! level ice area fraction (of grid cell ?)
         vlvl        ! level ice mean thickness

      real (kind=dbl_kind), intent(in) :: &
         aice     , & ! concentration of ice
         vice     , & ! volume per unit area of ice
         vsno         ! volume per unit area of snow

      real (kind=dbl_kind), dimension (:), intent(in) :: &
         aicen    , & ! concentration of ice
         vicen        ! volume per unit area of ice (m)

      real (kind=dbl_kind), intent(out) :: &
         hfreebd      , & ! freeboard (m)
         hdraft       , & ! draught of ice + snow column (Stoessel1993)
         hridge       , & ! ridge height
         distrdg      , & ! distance between ridges
         hkeel        , & ! keel depth
         dkeel        , & ! distance between keels
         lfloe        , & ! floe length (m)
         dfloe        , & ! distance between floes
         Cdn_ocn      , & ! ocean-ice neutral drag coefficient
         Cdn_ocn_skin , & ! drag coefficient due to skin drag
         Cdn_ocn_floe , & ! drag coefficient due to floe edges
         Cdn_ocn_keel , & ! drag coefficient due to keels
         Cdn_atm      , & ! ice-atmosphere drag coefficient
         Cdn_atm_skin , & ! drag coefficient due to skin drag
         Cdn_atm_floe , & ! drag coefficient due to floe edges
         Cdn_atm_pond , & ! drag coefficient due to ponds
         Cdn_atm_rdg      ! drag coefficient due to ridges

      real (kind=dbl_kind), parameter :: &
                                      ! [,] = range of values that can be tested
         csw       = 0.002_dbl_kind ,&! ice-ocn drag coefficient [0.0005,0.005]
         csa       = 0.0005_dbl_kind,&! ice-air drag coefficient [0.0001,0.001]
         mrdg      = c20            ,&! screening effect see Lu2011 [5,50]
         mrdgo     = c10            ,&! screening effect see Lu2011 [5,50]
         beta      = p5             ,&! power exponent appearing in astar and
                                      ! L=Lmin(A*/(A*-A))**beta [0,1]
         Lmin      = c8             ,&! min length of floe (m) [5,100]
         Lmax      = 300._dbl_kind  ,&! max length of floe (m) [30,3000]
         cfa       = p2             ,&! Eq. 12 ratio of local from drag over
                                      ! geometrical parameter [0,1]
         cfw       = p2             ,&! Eq. 15 ratio of local from drag over
                                      ! geometrical parameter [0,1]
         cpa       = p2             ,&! Eq. 16 ratio of local form drag over
                                      ! geometrical parameter [0,1]
         cra       = p2             ,&! Eq. 10 local form drag coefficient [0,1]
         crw       = p2             ,&! Eq. 11 local form drag coefficient [0,1]
         sl        = 22._dbl_kind   ,&! Sheltering parameter Lupkes2012 [10,30]
         lpmin     = 2.26_dbl_kind  ,&! min pond length (m) see Eq. 17 [1,10]
         lpmax     = 24.63_dbl_kind ,&! max pond length (m) see Eq. 17 [10,100]
         tanar     = p4             ,&! 0.25 sail slope = 14 deg [0.4,1]
         tanak     = p4             ,&! 0.58 keel slope = 30 deg [0.4,1]
         phir      = 0.8_dbl_kind   ,&! porosity of ridges [0.4,1]
         phik      = 0.8_dbl_kind   ,&! porosity of keels  [0.4,1]
         hkoverhr  = c4             ,&! hkeel/hridge ratio [4,8]
         dkoverdr  = c1             ,&! dkeel/distrdg ratio [1,5]
         sHGB      = 0.18_dbl_kind  ,&! Lupkes2012 Eq. 28, Hanssen1988,
                                      ! Steele1989 suggest instead 0.18
         alpha2    = c0             ,&! weight functions for area of
         beta2     = p75              ! ridged ice [0,1]

       integer (kind=int_kind) :: &
         n            ! category index

      real (kind=dbl_kind) :: &
         astar,     & ! new constant for form drag
         ctecaf,    & ! constante
         ctecwf,    & ! constante
         sca,       & ! wind attenuation function
         scw,       & ! ocean attenuation function
         lp,        & ! pond length (m)
         ctecar,    &
         ctecwk,    &
         ai, aii,   & ! ice area and its inverse
         ocnrufi,   & ! inverse ocean roughness
         icerufi,   & ! inverse ice roughness
         tmp1         ! temporary

      real (kind=dbl_kind) :: &
         apond    , & ! melt pond fraction of grid cell
         ardg     , & ! ridged ice area fraction of grid cell
         vrdg         ! ridged ice mean thickness

      real (kind=dbl_kind), parameter :: &
         ocnruf   = 0.000327_dbl_kind ! ocean surface roughness (m)

      real (kind=dbl_kind), parameter :: &
         camax    = 0.02_dbl_kind , & ! Maximum for atmospheric drag
         cwmax    = 0.06_dbl_kind     ! Maximum for ocean drag

      character(len=*),parameter :: subname='(neutral_drag_coeffs)'

      astar = c1/(c1-(Lmin/Lmax)**(c1/beta))

      !-----------------------------------------------------------------
      ! Initialize across entire grid
      !-----------------------------------------------------------------

      ocnrufi  = c1/ocnruf    ! inverse ocean roughness
      icerufi  = c1/iceruf    ! inverse ice roughness
      hfreebd=c0
      hdraft =c0
      hridge =c0
      distrdg=c0
      hkeel  =c0
      dkeel  =c0
      lfloe  =c0
      dfloe  =c0
      Cdn_ocn=dragio
      Cdn_ocn_skin=c0
      Cdn_ocn_floe=c0
      Cdn_ocn_keel=c0
      Cdn_atm = (vonkar/log(zref/iceruf)) * (vonkar/log(zref/iceruf))
      Cdn_atm_skin=c0
      Cdn_atm_floe=c0
      Cdn_atm_pond=c0
      Cdn_atm_rdg =c0

      if (aice > p001) then

         Cdn_atm_skin = csa
         Cdn_ocn_skin = csw

         ai  = aice
         aii = c1/ai

      !------------------------------------------------------------
      ! Compute average quantities
      !------------------------------------------------------------

         ! ponds
         apond = c0
         if (tr_pond) then
            do n = 1,ncat
               ! area of pond per unit area of grid cell
               apond = apond+apondn(n)*aicen(n)
            enddo
         endif

         ! draft and freeboard (see Eq. 27)
         hdraft = (rhoi*vice+rhos*vsno)*aii/rhow ! without ponds
         hfreebd = (vice+vsno)*aii-hdraft

         ! Do not allow draft larger than ice thickness (see Eq. 28)
         if (hdraft >= vice*aii) then
            ! replace excess snow with ice so hi~=hdraft
            hfreebd = (hdraft*ai*(c1-rhoi/rhow) + &
                      (vsno-(vice-hdraft*ai)*rhoi/rhos) * &
                      (c1-rhos/rhow))*aii ! Stoessel1993
         endif

         ! floe size parameterization see Eq. 13
         lfloe = Lmin * (astar / (astar - ai))**beta

         ! distance between floes parameterization see Eq. 14
         dfloe = lfloe * (c1/sqrt(ai) - c1)

         ! Relate ridge height and distance between ridges to
         ! ridged ice area fraction and ridged ice mean thickness
         ! Assumes total volume of ridged ice is split into ridges and keels.
         ! Then assume total ridges volume over total area of ridges =
         ! volume of one average ridge / area of one average ridge
         ! Same for keels.

         ardg=c0
         vrdg=c0
         do n=1,ncat
            ! ridged ice area fraction over grid cell
            ardg=ardg+(c1-alvl(n))*aicen(n)
            ! total ridged ice volume per unit grid cell area
            vrdg=vrdg+(c1-vlvl(n))*vicen(n)
         enddo

         ! hridge, hkeel, distrdg and dkeel estimates from CICE for
         ! simple triangular geometry
         if (ardg > p001) then
            ! see Eq. 25 and Eq. 26
            hridge = vrdg/ardg*c2 &
                   * (alpha2+beta2*hkoverhr/dkoverdr*tanar/tanak) &
                   / (phir*c1+phik*tanar/tanak*hkoverhr**c2/dkoverdr)
            distrdg = c2*hridge*ai/ardg &
                    * (alpha2/tanar+beta2/tanak*hkoverhr/dkoverdr)
            hkeel = hkoverhr * hridge
            dkeel = dkoverdr * distrdg

          ! Use the height of ridges relative to the mean freeboard of
          ! the pack.  Therefore skin drag and ridge drag differ in
          ! this code as compared to  Tsamados et al. (2014) equations
          ! 10 and 18, which reference both to sea level.
          tmp1 = max(c0,hridge - hfreebd)

      !------------------------------------------------------------
      ! Skin drag (atmo)
      !------------------------------------------------------------

          Cdn_atm_skin = csa*(c1 - mrdg*tmp1/distrdg)
          Cdn_atm_skin = max(min(Cdn_atm_skin,camax),c0)

      !------------------------------------------------------------
      ! Ridge effect (atmo)
      !------------------------------------------------------------

          if (tmp1 > puny) then
            sca = c1 - exp(-sHGB*distrdg/tmp1) ! see Eq. 9
            ctecar = cra*p5
            Cdn_atm_rdg = ctecar*tmp1/distrdg*sca* &
                       (log(tmp1*icerufi)/log(zref*icerufi))**c2
            Cdn_atm_rdg = min(Cdn_atm_rdg,camax)
          endif

          ! Use the depth of keels relative to the mean draft of
          ! the pack.  Therefore skin drag and keel drag differ in
          ! this code as compared to  Tsamados et al. (2014) equations
          ! 11 and 19, which reference both to  sea level. In some
          ! circumstances, hkeel can be less than hdraft because hkoverhr
          ! is constant, and max(c0,...) temporarily addresses this.
          tmp1 = max(c0,hkeel - hdraft)

      !------------------------------------------------------------
      ! Skin drag bottom ice (ocean)
      !------------------------------------------------------------

          Cdn_ocn_skin = csw * (c1 - mrdgo*tmp1/dkeel)
          Cdn_ocn_skin = max(min(Cdn_ocn_skin,cwmax), c0)

      !------------------------------------------------------------
      ! Keel effect (ocean)
      !------------------------------------------------------------

          if (tmp1 > puny) then
            scw = c1 - exp(-sHGB*dkeel/tmp1)
            ctecwk = crw*p5
            Cdn_ocn_keel = ctecwk*tmp1/dkeel*scw* &
                        (log(tmp1*icerufi)/log(zref*icerufi))**c2
            Cdn_ocn_keel = max(min(Cdn_ocn_keel,cwmax),c0)
          endif

         endif ! ardg > 0.001

      !------------------------------------------------------------
      ! Floe edge drag effect (atmo)
      !------------------------------------------------------------

        if (hfreebd > puny) then
          sca = c1 - exp(-sl*beta*(c1-ai))
          ctecaf = cfa*p5*(log(hfreebd*ocnrufi)/log(zref*ocnrufi))**c2*sca
          Cdn_atm_floe = ctecaf * hfreebd / lfloe
          Cdn_atm_floe = max(min(Cdn_atm_floe,camax),c0)
        endif

      !------------------------------------------------------------
      ! Pond edge effect (atmo)
      !------------------------------------------------------------

        if (hfreebd > puny) then
          sca = (apond)**(c1/(zref*beta))
          lp  = lpmin*(1-apond)+lpmax*apond
          Cdn_atm_pond = cpa*p5*sca*apond*hfreebd/lp &
                   * (log(hfreebd*ocnrufi)/log(zref*ocnrufi))**c2
          Cdn_atm_pond = min(Cdn_atm_pond,camax)
        endif

      !------------------------------------------------------------
      ! Floe edge drag effect (ocean)
      !------------------------------------------------------------

        if (hdraft > puny) then
          scw = c1 - exp(-sl*beta*(c1-ai))
          ctecwf = cfw*p5*(log(hdraft*ocnrufi)/log(zref*ocnrufi))**c2*scw
          Cdn_ocn_floe = ctecwf * hdraft / lfloe
          Cdn_ocn_floe = max(min(Cdn_ocn_floe,cwmax),c0)
        endif

      !------------------------------------------------------------
      ! Total drag coefficient (atmo)
      !------------------------------------------------------------

         Cdn_atm = Cdn_atm_skin + Cdn_atm_floe + Cdn_atm_pond + Cdn_atm_rdg
         Cdn_atm = min(Cdn_atm,camax)

      !------------------------------------------------------------
      ! Total drag coefficient (ocean)
      !------------------------------------------------------------

         Cdn_ocn = Cdn_ocn_skin + Cdn_ocn_floe + Cdn_ocn_keel
         Cdn_ocn = min(Cdn_ocn,cwmax)

      endif

      end subroutine neutral_drag_coeffs

!=======================================================================
!autodocument_start icepack_atm_boundary
!

      subroutine icepack_atm_boundary(sfctype,                   &
                                     Tsf,         potT,          &
                                     uatm,        vatm,          &
                                     wind,        zlvl,          &
                                     Qa,          rhoa,          &
                                     strx,        stry,          &
                                     Tref,        Qref,          &
                                     delt,        delq,          &
                                     lhcoef,      shcoef,        &
                                     Cdn_atm,                    &
                                     Cdn_atm_ratio_n,            &
                                     Qa_iso,      Qref_iso,      &
                                     uvel,        vvel,          &
                                     Uref,        zlvs)

      character (len=3), intent(in) :: &
         sfctype      ! ice or ocean

      real (kind=dbl_kind), intent(in) :: &
         Tsf      , & ! surface temperature of ice or ocean
         potT     , & ! air potential temperature  (K)
         uatm     , & ! x-direction wind speed (m/s)
         vatm     , & ! y-direction wind speed (m/s)
         wind     , & ! wind speed (m/s)
         zlvl     , & ! atm level height for momentum (and scalars if zlvs is not present) (m)
         Qa       , & ! specific humidity (kg/kg)
         rhoa         ! air density (kg/m^3)

      real (kind=dbl_kind), intent(inout) :: &
         Cdn_atm  , &    ! neutral drag coefficient
         Cdn_atm_ratio_n ! ratio drag coeff / neutral drag coeff

      real (kind=dbl_kind), intent(inout) :: &
         strx     , & ! x surface stress (N)
         stry         ! y surface stress (N)

      real (kind=dbl_kind), intent(inout) :: &
         Tref     , & ! reference height temperature  (K)
         Qref     , & ! reference height specific humidity (kg/kg)
         delt     , & ! potential T difference   (K)
         delq     , & ! humidity difference      (kg/kg)
         shcoef   , & ! transfer coefficient for sensible heat
         lhcoef       ! transfer coefficient for latent heat

      real (kind=dbl_kind), intent(in), dimension(:), optional :: &
         Qa_iso       ! specific isotopic humidity (kg/kg)

      real (kind=dbl_kind), intent(inout), dimension(:), optional :: &
         Qref_iso     ! reference specific isotopic humidity (kg/kg)

      real (kind=dbl_kind), intent(in), optional :: &
         uvel     , & ! x-direction ice speed (m/s)
         vvel     , & ! y-direction ice speed (m/s)
         zlvs         ! atm level height for scalars (if different than zlvl) (m)

      real (kind=dbl_kind), intent(out), optional :: &
         Uref         ! reference height wind speed (m/s)

!autodocument_end

      ! local variables

      real (kind=dbl_kind) :: &
         l_uvel, l_vvel, l_Uref

      logical (kind=log_kind), save :: &
         first_call_ice = .true.   ! first call flag

      character(len=*),parameter :: subname='(icepack_atm_boundary)'

      !------------------------------------------------------------
      ! Check optional arguments
      ! Need separate first_call flags for 'ice' and 'ocn' sfctype
      !------------------------------------------------------------

      if (sfctype == 'ice') then
      if (icepack_chkoptargflag(first_call_ice)) then
         if (tr_iso) then
            if (.not.(present(Qa_iso).and.present(Qref_iso))) then
              call icepack_warnings_add(subname//' error in fiso_ocn argument, tr_iso=T')
              call icepack_warnings_setabort(.true.,__FILE__,__LINE__)
              return
            endif
         endif
      endif
      endif

      l_uvel = c0
      l_vvel = c0
      l_Uref = c0
      if (present(uvel)) then
         l_uvel = uvel
      endif
      if (present(vvel)) then
         l_vvel = vvel
      endif

      Cdn_atm_ratio_n = c1

      if (trim(atmbndy) == 'constant') then
         call atmo_boundary_const (sfctype,  calc_strair, &
                                   uatm,     vatm,     &
                                   wind,     rhoa,     &
                                   strx,     stry,     &
                                   Tsf,      potT,     &
                                   Qa,                 &
                                   delt,     delq,     &
                                   lhcoef,   shcoef    )
         if (icepack_warnings_aborted(subname)) return
      else
         call atmo_boundary_layer (sfctype,                 &
                                   calc_strair, formdrag,   &
                                   Tsf,      potT,          &
                                   uatm,     vatm,          &
                                   wind,     zlvl,          &
                                   Qa,       rhoa,          &
                                   strx,     stry,          &
                                   Tref,     Qref,          &
                                   delt,     delq,          &
                                   lhcoef,   shcoef,        &
                                   Cdn_atm,                 &
                                   Cdn_atm_ratio_n,         &
                                   Qa_iso=Qa_iso,           &
                                   Qref_iso=Qref_iso,       &
                                   uvel=l_uvel, vvel=l_vvel,&
                                   Uref=l_Uref, zlvs=zlvs   )
         if (icepack_warnings_aborted(subname)) return
      endif ! atmbndy

      if (present(Uref)) then
         Uref = l_Uref
      endif

      if (sfctype == 'ice') then
         first_call_ice = .false.
      endif

      end subroutine icepack_atm_boundary

!=======================================================================

      function compute_stability_parameter(zlvl , thva , &
                                           ustar, tstar, &
                                           qstar, Qa, &
                                           use_stability_limiter)    &
                                           result(hol)

      real (kind=dbl_kind), intent(in) :: &
         zlvl     , & ! atm level height (m)
         thva     , & ! virtual temperature      (K)
         ustar    , & ! turbulent scale for momentum
         tstar    , & ! turbulent scale for temperature
         qstar    , & ! turbulent scale for humidity
         Qa           ! specific humidity (kg/kg)
         
      logical (kind=log_kind), intent(in) :: &
         use_stability_limiter ! if true, use C0 regularization of psi

      real (kind=dbl_kind) :: &
         hol          ! H (at zlvl) over L

      character(len=*),parameter :: subname='(compute_stability_parameter)'

      hol = vonkar * gravit * zlvl &
               * (tstar/thva &
               + qstar/(c1/zvir+Qa)) &
               / ustar**2
      if (use_stability_limiter) then
         hol = sign( min(abs(hol),c10), hol)
      endif

      end function compute_stability_parameter

!=======================================================================

      subroutine compute_stability_function(qty, hol, stable, psi, use_ice_atm_flux_reg, &
                                            ice_atm_flux_eps)

      character (len=*), intent(in) :: &
         qty          ! 'momentum' or 'scalar'

      real (kind=dbl_kind), intent(in) :: &
         hol         , & ! H over L
         ice_atm_flux_eps ! width of regularization of psi

      logical (kind=log_kind), intent(in) :: &
         use_ice_atm_flux_reg ! if true, use C0 regularization of psi

      real (kind=dbl_kind), intent(out) :: &
         psi          , & ! stability function at hol
         stable           ! unit step function at hol

      ! local variables

      real (kind=dbl_kind) :: &
         psi_stable_right, & ! stable branch at ice_atm_flux_eps
         psi_unstable_left   ! unstable branch at -ice_atm_flux_eps

      character(len=*),parameter :: subname='(compute_stability_function)'

      stable = p5 + sign(p5 , hol)

      if(trim(qty) /= 'momentum' .and. trim(qty) /= 'scalar') then
         call icepack_warnings_add(subname//' incorrect qty: ' // qty)
         call icepack_warnings_setabort(.true.,__FILE__,__LINE__)
         return
      endif

      if (use_ice_atm_flux_reg) then
         if (hol < -ice_atm_flux_eps) then
            if (trim(qty) == 'momentum') then
               psi = psi_momentum_unstable(hol)
            else
               psi = psi_scalar_unstable(hol)
            endif
         elseif (hol < ice_atm_flux_eps) then
            ! linear interpolation across unstable and stable branches
            psi_stable_right = psi_stable(ice_atm_flux_eps)
            if (trim(qty) == 'momentum') then
               psi_unstable_left = psi_momentum_unstable(-ice_atm_flux_eps)
            elseif (trim(qty) == 'scalar') then
               psi_unstable_left = psi_scalar_unstable(-ice_atm_flux_eps)
            endif

            psi = (psi_stable_right-psi_unstable_left) / (c2 * ice_atm_flux_eps) * hol &
                  + (psi_stable_right+psi_unstable_left) / c2
         else
            psi = psi_stable(hol)
         endif
      else
         if (stable == c1) then
            psi = psi_stable(hol)
         elseif (trim(qty) == 'momentum') then
            psi = psi_momentum_unstable(hol)
         else
            psi = psi_scalar_unstable(hol)
         endif
      endif ! end C0 regularization of psi

   end subroutine compute_stability_function

!------------------------------------------------------------
! Define functions
!------------------------------------------------------------

!=======================================================================

      real(kind=dbl_kind) function psi_stable(hol)

      real(kind=dbl_kind), intent(in) :: hol

      psi_stable = -(0.7_dbl_kind*hol &
                 + 0.75_dbl_kind*(hol-14.3_dbl_kind) &
                 * exp(-0.35_dbl_kind*hol) + 10.7_dbl_kind)

      end function psi_stable

!=======================================================================

      real(kind=dbl_kind) function psi_momentum_unstable(hol)

      real(kind=dbl_kind), intent(in) :: hol

      real(kind=dbl_kind) :: xd

      xd = capital_X(hol)

      psi_momentum_unstable = log((c1+xd*(c2+xd))*(c1+xd*xd)/c8) &
                              - c2*atan(xd) + pih

      end function psi_momentum_unstable

!=======================================================================

      real(kind=dbl_kind) function psi_scalar_unstable(hol)

      real(kind=dbl_kind), intent(in) :: hol

      real(kind=dbl_kind) :: xd

      xd = capital_X(hol)

      psi_scalar_unstable =  c2 * log((c1 + xd*xd)/c2)

      end function psi_scalar_unstable

!=======================================================================

      real(kind=dbl_kind) function capital_X(hol)

      real(kind=dbl_kind), intent(in) :: hol

      capital_X =  sqrt(max(sqrt(abs(c1 - c16*hol)) , c1))

      end function capital_X

!=======================================================================

      end module icepack_atmo

!=======================================================================
